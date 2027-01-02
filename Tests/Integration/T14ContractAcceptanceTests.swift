import ByStoreDomain
@_spi(WidgetProjectionTesting) import ByStoreInfrastructure
import ByStoreWidgetShared
import CryptoKit
import Darwin
import Foundation
import XCTest

@MainActor final class T14ContractAcceptanceTests: XCTestCase {
    func testInstalledV1AdvancesToAtomicV2AndBecomesStaleExactlyAtExpiry() async throws {
        let fixture = try WidgetGenerationFixture()
        defer { fixture.remove() }
        let root = fixture.root
        let now = fixture.now
        let previousData = Data(Self.v1.utf8)
        let previous = try WidgetProjectionDTO.Snapshot.decode(previousData)
        let store = WidgetProjectionStore(root: root, clock: fixture.clock)
        _ = try await store.commit(revision: .init(rawValue: 1), expectedRevision: 0,
            snapshot: previousData, icons: [:], deadline: fixture.deadline, revalidate: {})
        XCTAssertEqual(previous.version, 1)
        XCTAssertTrue(previous.supportedActions.isEmpty)
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.read(in: root, at: now), .current(previous))

        let current = try fixture.current
        let icon = try fixture.wireIcon
        let published = try await store.commit(revision: .init(rawValue: 2), expectedRevision: 1,
            snapshot: current.encode(), icons: [try fixture.icon: fixture.png], deadline: fixture.deadline) {
            XCTAssertEqual(WidgetProjectionDTO.Snapshot.read(in: root, at: now), .current(previous))
            XCTAssertNil(WidgetProjectionDTO.Snapshot.readIcon(icon, in: root))
        }
        XCTAssertEqual(published.rawValue, 2)
        XCTAssertEqual(current.version, 2)
        XCTAssertEqual(current.supportedActions, [.openApplication])
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.read(in: root, at: now), .current(current))
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.readIcon(icon, in: root), fixture.png)
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.read(in: root, at: current.expiresAt), .stale(current))

        let future = Data(Self.v1.replacingOccurrences(of: "\"version\":1", with: "\"version\":99").utf8)
        XCTAssertThrowsError(try WidgetProjectionDTO.Snapshot.decode(future)) {
            XCTAssertEqual($0 as? WidgetWireError, .unsupportedVersion)
        }
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.read(in: root, at: now), .current(current))
    }

    func testLostReadbackReopensOneCompleteGenerationAndExpiredWriteCannotReplaceIt() async throws {
        let fixture = try WidgetGenerationFixture()
        defer { fixture.remove() }
        let store = WidgetProjectionStore(root: fixture.root, clock: fixture.clock) { $0 == .readback }
        let current = try fixture.current
        let icon = try fixture.wireIcon
        let snapshot = try current.encode()
        let icons = [try fixture.icon: fixture.png]
        do {
            _ = try await store.commit(revision: .init(rawValue: 2), expectedRevision: 1,
                snapshot: snapshot, icons: icons, deadline: fixture.deadline, revalidate: {})
            XCTFail("No generation was observed at revision 1")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let good = WidgetProjectionStore(root: fixture.root, clock: fixture.clock)
        _ = try await good.commit(revision: .init(rawValue: 1), expectedRevision: 0, snapshot: Data(Self.v1.utf8),
            icons: [:], deadline: fixture.deadline, revalidate: {})
        do {
            _ = try await store.commit(revision: .init(rawValue: 2), expectedRevision: 1,
                snapshot: snapshot, icons: icons, deadline: fixture.deadline, revalidate: {})
            XCTFail("A lost readback cannot confirm an outcome")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.read(in: fixture.root, at: fixture.now), .current(current))
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.readIcon(icon, in: fixture.root), fixture.png)
        let reconciled = try await good.commit(revision: .init(rawValue: 2), expectedRevision: 1,
            snapshot: snapshot, icons: icons, deadline: fixture.deadline, revalidate: {})
        XCTAssertEqual(reconciled.rawValue, 2)
        do {
            _ = try await good.commit(revision: .init(rawValue: 3), expectedRevision: 2, snapshot: snapshot,
                icons: [:], deadline: .init(instant: fixture.clock.now()), revalidate: {
                    XCTFail("An expired writer cannot reach final revalidation")
                })
            XCTFail("An expired writer cannot advance the generation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.read(in: fixture.root, at: fixture.now), .current(current))
        XCTAssertEqual(WidgetProjectionDTO.Snapshot.readIcon(icon, in: fixture.root), fixture.png)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(".staging").path))
    }

    private static let v1 =
        #"{"applications":[{"activity":"active","displayName":"Test app","id":"74531AEB-0905-4058-8CBD-50FCDB2EEFD1"}],"expiresAt":1800000060,"lastUpdated":1800000000,"revision":1,"version":1}"#
}

private struct WidgetGenerationFixture {
    struct Clock: MonotonicClock {
        func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
    }

    let root: URL
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = Clock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
    let png: Data

    init() throws {
        png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGPQidjwHwAEHAI0Xd5boAAAAABJRU5ErkJggg=="))
        let temporary = FileManager.default.temporaryDirectory
        let resolved = temporary.withUnsafeFileSystemRepresentation { $0.flatMap { realpath($0, nil) } }
        let canonical = try XCTUnwrap(resolved)
        defer { free(canonical) }
        root = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            .appendingPathComponent("widget-generation-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    var icon: WidgetIconReference {
        get throws { try .init(digest: .init(bytes: Data(SHA256.hash(data: png))), pixelWidth: 1, pixelHeight: 1) }
    }

    var wireIcon: WidgetProjectionDTO.Snapshot.Icon {
        get throws { try .init(digest: icon.digest.hex, pixelWidth: 1, pixelHeight: 1) }
    }

    var current: WidgetProjectionDTO.Snapshot {
        get throws {
            try .init(revision: 2, lastUpdated: now, expiresAt: now.addingTimeInterval(60),
                applications: [.init(id: XCTUnwrap(UUID(uuidString: "74531AEB-0905-4058-8CBD-50FCDB2EEFD1")),
                    displayName: "Test app", activity: .active, icon: wireIcon)], supportedActions: [.openApplication])
        }
    }
}
