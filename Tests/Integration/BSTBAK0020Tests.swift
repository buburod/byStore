import ByStoreWidgetShared
import Darwin
import Foundation
import XCTest

final class BSTBAK0020Tests: XCTestCase, @unchecked Sendable {
    private typealias Transfer = HelperTransferDTO
    private typealias Engine = ContainerCopyEngine

    private struct Fixture {
        let home: URL
        let documents: URL
        let library: URL
        let group: URL
        let stage: URL
        let installationID = UUID()

        var roots: [String: URL] {
            ["App/Documents": documents, "App/Library": library, "Groups/group.example.owner": group]
        }

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("BSTBAK0020-" + UUID().uuidString)
            documents = home.appendingPathComponent("Documents")
            library = home.appendingPathComponent("Library")
            group = home.appendingPathComponent("OwnerGroup")
            stage = home.appendingPathComponent("Staging")
            for item in [documents, library, group, stage] {
                try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
            }
        }

        func write(_ value: String, to path: String, in directory: URL) throws {
            try Data(value.utf8).write(to: directory.appendingPathComponent(path))
        }

        func request(action: Transfer.Action = .backup) -> Transfer.Request {
            let binding = Transfer.Binding(
                installationID: installationID, scopeDigest: String(repeating: "a", count: 64),
                helperBundleID: "com.example.bystore.helper", helperVersion: "1.0", transferGroupID: "group.example.transfer",
                transferRootID: UUID(), operationID: UUID(), attemptID: UUID(), nonce: UUID(), expiresAtMilliseconds: 12_000
            )
            return Transfer.Request(binding: binding, action: action, backupRecordID: UUID())
        }

        func router(_ request: Transfer.Request) -> HelperRequestRouter {
            HelperRequestRouter(expected: request, currentBinding: { request.binding }, nowMilliseconds: { 100 }, claim: { _ in true })
        }

        func grant(_ request: Transfer.Request, source: Engine.Source? = nil, destination: URL? = nil) -> Engine.Grant {
            Engine.Grant(binding: request.binding, roots: roots.keys.sorted(), source: source ?? .containers(roots),
                         stagingDirectory: destination ?? stage)
        }

        func capture() async throws -> (capture: Engine.Capture, callback: Data) {
            let expected = request()
            return try await router(expected).stageCopy(Transfer.encode(expected), callbackID: UUID()) { _ in
                grant(expected)
            }
        }
    }

    private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try await body(fixture)
    }

    func testCopiesExactRootsAndVerifiesManifestWithExplicitExclusions() async throws {
        try await withFixture { fixture in
            try fixture.write("app", to: "data", in: fixture.documents)
            try fixture.write("private", to: "cache", in: fixture.library)
            try fixture.write("group", to: "shared", in: fixture.group)
            try fixture.write("hidden", to: ".metadata", in: fixture.documents)
            try FileManager.default.createDirectory(at: fixture.documents.appendingPathComponent("Inbox"),
                                                    withIntermediateDirectories: false)
            let result = try await fixture.capture()
            XCTAssertTrue(result.capture.manifest.complete)
            XCTAssertEqual(result.capture.manifest.totalBytes, 15)
            XCTAssertEqual(result.capture.manifest.entries.map(\.root), ["App/Documents","App/Library","Groups/group.example.owner"])
            XCTAssertEqual(result.capture.manifest.omissions.map(\.reason), [.hidden, .inbox])
            let callback = try Transfer.decodeCallback(result.callback)
            XCTAssertEqual(callback.manifest, result.capture.receipt)
            XCTAssertEqual(callback.binding, result.capture.manifest.binding)
            let output = fixture.stage.appendingPathComponent("candidate/App/Documents/data")
            XCTAssertEqual(try Data(contentsOf: output), Data("app".utf8))
            XCTAssertEqual(try Data(contentsOf: fixture.documents.appendingPathComponent("data")), Data("app".utf8))
        }
    }

    func testUnsupportedObjectsAreReportedAndNeverCopied() async throws {
        try await withFixture { fixture in
            let sentinel = fixture.home.appendingPathComponent("private-sentinel")
            try Data("outside".utf8).write(to: sentinel)
            try FileManager.default.createSymbolicLink(at: fixture.documents.appendingPathComponent("link"),
                                                      withDestinationURL: sentinel)
            XCTAssertEqual(Darwin.link(sentinel.path, fixture.library.appendingPathComponent("hard").path), 0)
            XCTAssertEqual(mkfifo(fixture.library.appendingPathComponent("pipe").path, 0o600), 0)
            let result = try await fixture.capture()
            XCTAssertFalse(result.capture.manifest.complete)
            XCTAssertEqual(result.capture.manifest.omissions.map(\.reason), [.unsafeLink, .unsafeLink, .unsupportedType])
            XCTAssertTrue(result.capture.manifest.entries.isEmpty)
            XCTAssertEqual(try Data(contentsOf: sentinel), Data("outside".utf8))
            XCTAssertFalse(String(reflecting: result.capture).contains(fixture.group.lastPathComponent))
        }
    }

    func testWrongGroupCannotOpenRootsAndUnknownRootVocabularyCannotStage() async throws {
        try await withFixture { fixture in
            let request = fixture.request()
            let unrelated = fixture.request()
            do {
                _ = try await fixture.router(request).stageCopy(Transfer.encode(unrelated), callbackID: UUID()) { _ in
                    XCTFail("Unadmitted request resolved its roots")
                    return fixture.grant(request)
                }
                XCTFail("Unadmitted request staged a copy")
            } catch {
                XCTAssertEqual(error as? Transfer.WireError, .wrongScope)
            }
            do {
                _ = try await fixture.router(request).stageCopy(Transfer.encode(request), callbackID: UUID()) { _ in
                    Engine.Grant(binding: request.binding, roots: ["App/Documents","App/Library","Groups/.."],
                                 source: .containers(fixture.roots), stagingDirectory: fixture.stage)
                }
                XCTFail("Invalid root vocabulary staged a copy")
            } catch {
                XCTAssertEqual(error as? Engine.CopyFailure, .wrongGrant)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.stage.path), [])
        }
    }

    func testPositiveRestoreRechecksExactManifestAndPreservesOriginal() async throws {
        try await withFixture { fixture in
            try fixture.write("retained", to: "data", in: fixture.documents)
            let original = try await fixture.capture()
            let source = fixture.stage.appendingPathComponent("candidate")
            let destination = fixture.home.appendingPathComponent("restore")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let request = fixture.request(action: .restore)
            let result = try await fixture.router(request).stageCopy(Transfer.encode(request), callbackID: UUID()) { _ in
                fixture.grant(request, source: .retained(source, original.capture.receipt), destination: destination)
            }
            XCTAssertTrue(result.capture.manifest.complete)
            XCTAssertEqual(result.capture.manifest.entries, original.capture.manifest.entries)
            XCTAssertEqual(result.capture.manifest.binding.nonce, request.binding.nonce)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("candidate/App/Documents/data")),
                           Data("retained".utf8))
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("App/Documents/data")), Data("retained".utf8))
        }
    }

    func testRestoreRejectsChangedContentOrManifestBeforeWriting() async throws {
        try await withFixture { fixture in
            try fixture.write("lastgood", to: "data", in: fixture.documents)
            let original = try await fixture.capture()
            let source = fixture.stage.appendingPathComponent("candidate")
            let destination = fixture.home.appendingPathComponent("restore")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let manifestPath = source.appendingPathComponent("manifest.json")
            let originalManifest = try Data(contentsOf: manifestPath)
            for alterManifest in [true, false] {
                if alterManifest {
                    try (originalManifest + Data([0x20])).write(to: manifestPath)
                } else {
                    try originalManifest.write(to: manifestPath)
                    try Data("modified".utf8).write(to: source.appendingPathComponent("App/Documents/data"))
                }
                let request = fixture.request(action: .restore)
                do {
                    _ = try await fixture.router(request).stageCopy(Transfer.encode(request), callbackID: UUID()) { _ in
                        fixture.grant(request, source: .retained(source, original.capture.receipt), destination: destination)
                    }
                    XCTFail("A changed restore source produced a candidate")
                } catch {
                    XCTAssertEqual(error as? Engine.CopyFailure, .verification)
                    XCTAssertFalse(String(reflecting: error).contains(fixture.home.lastPathComponent))
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
                XCTAssertEqual(try Data(contentsOf: fixture.documents.appendingPathComponent("data")), Data("lastgood".utf8))
            }
        }
    }

    func testRestoreRejectsManifestIdentityChangeDuringTreeReadback() async throws {
        try await withFixture { fixture in
            try fixture.write("lastgood", to: "data", in: fixture.documents)
            let original = try await fixture.capture()
            let source = fixture.stage.appendingPathComponent("candidate")
            let destination = fixture.home.appendingPathComponent("restore")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let request = fixture.request(action: .restore)
            let admitted = try await fixture.router(request).admit(Transfer.encode(request))
            let grant = fixture.grant(request, source: .retained(source, original.capture.receipt), destination: destination)
            var checks = 0
            XCTAssertThrowsError(try Engine().stage(admitted, grant: grant) {
                checks += 1
                // The fourth check begins the first root walk, after the manifest has been read.
                if checks == 4 {
                    let handle = try FileHandle(forWritingTo: source.appendingPathComponent("manifest.json"))
                    try handle.write(contentsOf: Data([0x20]))
                    try handle.close()
                }
            }) {
                XCTAssertEqual($0 as? Engine.CopyFailure, .verification)
            }
            XCTAssertGreaterThanOrEqual(checks, 4)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        }
    }

    func testExactLimitAndOverLimitPreserveThePriorCandidate() async throws {
        try await withFixture { fixture in
            try fixture.write("abcd", to: "data", in: fixture.documents)
            let request = fixture.request()
            let accepted = try await fixture.router(request).stageCopy(Transfer.encode(request), callbackID: UUID(),
                                                                      limits: .init(bytes: 4, entries: 1)) { _ in
                fixture.grant(request)
            }
            XCTAssertEqual(accepted.capture.manifest.totalBytes, 4)
            let nextDirectory = fixture.home.appendingPathComponent("next")
            try FileManager.default.createDirectory(at: nextDirectory, withIntermediateDirectories: false)
            let next = fixture.request()
            do {
                _ = try await fixture.router(next).stageCopy(Transfer.encode(next), callbackID: UUID(),
                                                             limits: .init(bytes: 3, entries: 1)) { _ in
                    fixture.grant(next, destination: nextDirectory)
                }
                XCTFail("Over-limit copy succeeded")
            } catch {
                XCTAssertEqual(error as? Engine.CopyFailure, .limit)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: nextDirectory.appendingPathComponent("candidate/manifest.json").path))
            XCTAssertEqual(try Data(contentsOf: fixture.stage.appendingPathComponent("candidate/App/Documents/data")), Data("abcd".utf8))
        }
    }

    func testInterruptedRestoreStopsWithoutPublishingOrMutatingSource() async throws {
        try await withFixture { fixture in
            try fixture.write("lastgood", to: "data", in: fixture.documents)
            let original = try await fixture.capture()
            let source = fixture.stage.appendingPathComponent("candidate")
            let destination = fixture.home.appendingPathComponent("restore")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let request = fixture.request(action: .restore)
            let admitted = try await fixture.router(request).admit(Transfer.encode(request))
            let grant = fixture.grant(request, source: .retained(source, original.capture.receipt), destination: destination)
            XCTAssertThrowsError(try Engine().stage(admitted, grant: grant) {
                if FileManager.default.fileExists(atPath: destination.appendingPathComponent("candidate").path) {
                    throw Transfer.WireError.cancelled
                }
            }) {
                XCTAssertEqual($0 as? Transfer.WireError, .cancelled)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("candidate/manifest.json").path))
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("App/Documents/data")), Data("lastgood".utf8))
        }
    }

    func testCannotStageOverAnExistingCandidateOrUseOverlappingRoots() async throws {
        try await withFixture { fixture in
            try fixture.write("lastgood", to: "data", in: fixture.documents)
            _ = try await fixture.capture()
            let request = fixture.request()
            do {
                _ = try await fixture.router(request).stageCopy(Transfer.encode(request), callbackID: UUID()) { _ in
                    fixture.grant(request)
                }
                XCTFail("Existing candidate was overwritten")
            } catch {
                XCTAssertEqual(error as? Engine.CopyFailure, .candidateExists)
            }
            let overlap = fixture.request()
            do {
                _ = try await fixture.router(overlap).stageCopy(Transfer.encode(overlap), callbackID: UUID()) { _ in
                    fixture.grant(overlap, destination: fixture.documents)
                }
                XCTFail("Stage was allowed inside a source root")
            } catch {
                XCTAssertEqual(error as? Engine.CopyFailure, .wrongGrant)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.stage.appendingPathComponent("candidate/App/Documents/data")), Data("lastgood".utf8))
        }
    }
}
