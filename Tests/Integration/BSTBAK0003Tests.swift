import Foundation
import XCTest
import ByStoreWidgetShared

final class BSTBAK0003Tests: XCTestCase, @unchecked Sendable {
    private typealias Transfer = HelperTransferDTO

    private struct Fixture {
        let binding = Transfer.Binding(
            installationID: UUID(), scopeDigest: String(repeating: "a", count: 64),
            helperBundleID: "com.example.bystore.fixture-helper", helperVersion: "1.0",
            transferGroupID: "group.example.private-transfer-fixture", transferRootID: UUID(),
            operationID: UUID(), attemptID: UUID(), nonce: UUID(), expiresAtMilliseconds: 12_000
        )
        let backupRecordID = UUID()

        var request: Transfer.Request {
            Transfer.Request(binding: binding, action: .backup, backupRecordID: backupRecordID)
        }

        func manifest(_ record: UUID? = nil, bytes: UInt64 = 512) throws -> Transfer.ManifestReceipt {
            try Transfer.ManifestReceipt(
                backupRecordID: record ?? backupRecordID, digest: String(repeating: "d", count: 64), byteCount: bytes
            )
        }

        func router(
            current: Transfer.Binding? = nil, now: UInt64 = 100,
            claim: @escaping @Sendable (Transfer.Binding) async throws -> Bool = { _ in true }
        ) -> HelperRequestRouter {
            let current = current ?? binding
            return HelperRequestRouter(expected: request, currentBinding: { current }, nowMilliseconds: { now }, claim: claim)
        }

        func replacing(_ name: String, with value: Any) throws -> Data {
            var object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Transfer.encode(request)) as? [String: Any]
            )
            var binding = try XCTUnwrap(object["binding"] as? [String: Any])
            binding[name] = value
            object["binding"] = binding
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        }
    }

    private actor Lease {
        private(set) var claimed = false

        func consume() -> Bool {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    private actor ClaimGate {
        private var release: CheckedContinuation<Bool, Never>?
        private var entered: CheckedContinuation<Void, Never>?

        func claim() async -> Bool {
            await withCheckedContinuation { release in
                self.release = release
                self.entered?.resume()
                self.entered = nil
            }
        }

        func waitForClaim() async {
            guard release == nil else { return }
            await withCheckedContinuation { entered = $0 }
        }

        func finish() {
            release?.resume(returning: true)
            release = nil
        }
    }

    func testV1RequestAndExactManifestReceiptRoundTrip() async throws {
        let fixture = Fixture()
        let router = fixture.router()
        let bytes = try Transfer.encode(fixture.request)
        XCTAssertEqual(try Transfer.decodeRequest(bytes), fixture.request)
        let admitted = try await router.admit(bytes)
        let id = UUID()
        let manifest = try fixture.manifest(bytes: Transfer.maximumManifestBytes)
        let callback = try await router.callback(for: admitted, manifest: manifest, callbackID: id)
        XCTAssertEqual(try Transfer.decodeCallback(callback), .init(binding: fixture.binding, callbackID: id, manifest: manifest))
        XCTAssertEqual(try Transfer.encode(Transfer.decodeCallback(callback)), callback)
    }

    func testRejectsWrongHelperInstallationGroupScopeAndAttemptBeforeClaim() async throws {
        let fixture = Fixture()
        let lease = Lease()
        let router = fixture.router { _ in await lease.consume() }
        let replacements: [(String, Any)] = [
            ("installationID", UUID().uuidString), ("scopeDigest", String(repeating: "b", count: 64)),
            ("helperBundleID", "com.example.bystore.foreign-helper"), ("helperVersion", "2.0"),
            ("transferGroupID", "group.example.foreign"), ("transferRootID", UUID().uuidString),
            ("operationID", UUID().uuidString), ("attemptID", UUID().uuidString),
            ("nonce", UUID().uuidString), ("expiresAtMilliseconds", 36_000)
        ]
        for (field, replacement) in replacements {
            do {
                _ = try await router.admit(fixture.replacing(field, with: replacement))
                XCTFail("Accepted different \(field)")
            } catch {
                XCTAssertEqual(error as? Transfer.WireError, .wrongScope)
            }
        }
        let claimed = await lease.claimed
        XCTAssertFalse(claimed)
        _ = try await router.admit(Transfer.encode(fixture.request))
    }

    func testRejectsStaleGrantActionAndExactExpiry() async throws {
        let fixture = Fixture()
        let lease = Lease()
        let bytes = try Transfer.encode(fixture.request)
        let wrongAction = try Transfer.encode(
            Transfer.Request(binding: fixture.binding, action: .restore, backupRecordID: fixture.backupRecordID)
        )
        let live = fixture.router { _ in await lease.consume() }
        let stale = fixture.router(current: Fixture().binding, claim: { _ in await lease.consume() })
        let expired = fixture.router(now: fixture.binding.expiresAtMilliseconds, claim: { _ in await lease.consume() })
        for (router, request, expected) in [(live, wrongAction, Transfer.WireError.wrongScope),
                                            (stale, bytes, .wrongScope), (expired, bytes, .expired)] {
            do {
                _ = try await router.admit(request)
                XCTFail("Accepted a rejected request")
            } catch {
                XCTAssertEqual(error as? Transfer.WireError, expected)
            }
        }
        let claimed = await lease.claimed
        XCTAssertFalse(claimed)
    }

    func testRejectsReplayAcrossRoutersAndCallbackForDifferentRecord() async throws {
        let fixture = Fixture()
        let lease = Lease()
        let router = fixture.router { _ in await lease.consume() }
        let another = fixture.router { _ in await lease.consume() }
        let bytes = try Transfer.encode(fixture.request)
        let admitted = try await router.admit(bytes)
        for instance in [router, another] {
            do {
                _ = try await instance.admit(bytes)
                XCTFail("Accepted replay")
            } catch {
                XCTAssertEqual(error as? Transfer.WireError, .replayed)
            }
        }
        do {
            _ = try await router.callback(for: admitted, manifest: fixture.manifest(UUID()), callbackID: UUID())
            XCTFail("Returned a callback for another backup")
        } catch {
            XCTAssertEqual(error as? Transfer.WireError, .wrongScope)
        }
        let manifest = try fixture.manifest()
        _ = try await router.callback(for: admitted, manifest: manifest, callbackID: UUID())
        do {
            _ = try await router.callback(for: admitted, manifest: manifest, callbackID: UUID())
            XCTFail("Returned a second callback")
        } catch {
            XCTAssertEqual(error as? Transfer.WireError, .replayed)
        }
    }

    func testCancellationAfterClaimPublishesNoAdmissionAndNoDuplicateClaim() async throws {
        let gate = ClaimGate()
        let fixture = Fixture()
        let router = fixture.router { _ in await gate.claim() }
        let bytes = try Transfer.encode(fixture.request)
        let inFlight = Task { try await router.admit(bytes) }
        await gate.waitForClaim()
        do {
            _ = try await router.admit(bytes)
            XCTFail("Accepted concurrent replay")
        } catch {
            XCTAssertEqual(error as? Transfer.WireError, .replayed)
        }
        inFlight.cancel()
        await gate.finish()
        do {
            _ = try await inFlight.value
            XCTFail("Delivered a cancelled admission")
        } catch {
            XCTAssertEqual(error as? Transfer.WireError, .cancelled)
        }
    }

    func testRejectsUnsupportedSchemaUnknownFieldsDuplicatesAndOversizedInput() throws {
        let fixture = Fixture()
        let encoded = try Transfer.encode(fixture.request)
        let json = String(decoding: encoded, as: UTF8.self)
        let variations: [(Data, Transfer.WireError)] = [
            (Data(json.replacingOccurrences(of: "\"version\":1", with: "\"version\":2").utf8), .unsupportedVersion),
            (Data(("{\"path\":\"/private/fixture\"," + json.dropFirst()).utf8), .malformed),
            (Data(("{\"version\":1," + json.dropFirst()).utf8), .malformed),
            (Data((json + " ").utf8), .malformed),
            (Data(repeating: 0x20, count: Transfer.maximumMessageBytes + 1), .tooLarge)
        ]
        for (value, failure) in variations {
            XCTAssertThrowsError(try Transfer.decodeRequest(value)) { XCTAssertEqual($0 as? Transfer.WireError, failure) }
        }
        XCTAssertThrowsError(try Transfer.decodeRequest(fixture.replacing("helperBundleID", with: String(repeating: "x", count: 256)))) {
            XCTAssertEqual($0 as? Transfer.WireError, .malformed)
        }
    }

    func testRejectsRawCallbackAttachmentAndRedactsPrivateDiagnostics() throws {
        let fixture = Fixture()
        let callback = Transfer.Callback(binding: fixture.binding, callbackID: UUID(), manifest: try fixture.manifest())
        let encoded = try Transfer.encode(callback)
        let input = "{\"returnURL\":\"file:///private/fixture\"," + String(decoding: encoded, as: UTF8.self).dropFirst()
        XCTAssertThrowsError(try Transfer.decodeCallback(Data(input.utf8))) {
            XCTAssertEqual($0 as? Transfer.WireError, .malformed)
            XCTAssertFalse(String(reflecting: $0).contains("/private/fixture"))
        }
        XCTAssertThrowsError(try fixture.manifest(bytes: Transfer.maximumManifestBytes + 1)) {
            XCTAssertEqual($0 as? Transfer.WireError, .malformed)
        }
        for diagnostic in [String(describing: fixture.request), String(reflecting: callback), String(reflecting: fixture.binding)] {
            XCTAssertFalse(diagnostic.contains(fixture.binding.transferGroupID))
            XCTAssertFalse(diagnostic.contains(fixture.binding.nonce.uuidString))
            XCTAssertFalse(diagnostic.contains(callback.manifest.digest))
        }
    }
}
