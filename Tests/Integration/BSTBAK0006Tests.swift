import ByStoreDomain
import ByStoreWidgetShared
import ByStoreWorkflows
import Foundation
import XCTest

#if canImport(ByStore)
@testable import ByStore
#endif

@MainActor
final class BSTBAK0006Tests: XCTestCase {
    func testRealHelperWireMapsToExactOwnerReceiptOnce() async throws {
        let f = try CallbackFixture()
        let router = HelperRequestRouter(expected: f.request, currentBinding: { f.request.binding },
                                         nowMilliseconds: { f.clock.milliseconds() }, claim: { _ in true })
        let admission = try await router.admit(HelperTransferDTO.encode(f.request))
        let wire = try await router.callback(for: admission, manifest: f.wire.manifest, callbackID: f.wire.callbackID)
        let adapter = f.adapter(readCallback: { _ in wire })
        let receipt = try await adapter.receive(f.successURL)
        XCTAssertEqual(receipt.callbackID, f.wire.callbackID)
        XCTAssertEqual(receipt.backupID.recordID, f.plan.reservedBackupRecordID)
        XCTAssertEqual(receipt.operation, f.plan.operation)
        XCTAssertEqual(receipt.helperNonce, f.plan.helperNonce)
        XCTAssertEqual(receipt.scope, f.plan.scope)
        XCTAssertEqual(receipt.generations, f.plan.generations)
        XCTAssertEqual(receipt.manifestReceipt, f.manifest)
        XCTAssertEqual(receipt.backupID.manifestDigest.digest, f.manifest.id.digest.digest)
        XCTAssertEqual(try f.plan.accept(f.response, at: receipt.acceptedAt), receipt)

        await expect(.staleGeneration, fixture: f) { _ = try await adapter.receive(f.successURL) }
        let count = await f.owner.count
        XCTAssertEqual(count, 1)
    }

    func testMalformedRoutesAndWireNeverBecomeOwnerInput() async throws {
        let f = try CallbackFixture()
        let adapter = f.adapter(readCallback: { _ in
            XCTFail("Unrecognized URLs must not start a retained read")
            return nil
        })
        for raw in ["https://appbackupresponse/success", "bystore://appbackupresponse/success?path=private-sentinel",
                    "bystore://elsewhere/success", "bystore://appbackupresponse:99/success", "bystore://appbackupresponse/unknown"] {
            let url = try XCTUnwrap(URL(string: raw))
            await expect(.invalidInput, fixture: f) { _ = try await adapter.receive(url) }
        }

        for bytes in [Data("private-sentinel".utf8), Data(repeating: 0x31, count: HelperTransferDTO.maximumMessageBytes + 1),
                      f.bytes + Data([32]), try f.changedTopLevel("version", value: 2), try f.changedTopLevel("error", value: "private-sentinel")] {
            let malformed = f.adapter(readCallback: { _ in bytes }, readManifest: { _ in
                XCTFail("Unvalidated wire must not start a manifest read")
                return f.manifest
            })
            await expect(.invalidInput, fixture: f) { _ = try await malformed.receive(f.successURL) }
        }
        let count = await f.owner.count
        XCTAssertEqual(count, 0)
    }

    func testIncompatibleBindingAndRecordNeverReachManifestRead() async throws {
        let f = try CallbackFixture()
        let wrongID = UUID().uuidString
        for (field, value) in [
            ("installationID", wrongID), ("operationID", wrongID), ("attemptID", wrongID), ("nonce", wrongID),
            ("transferRootID", wrongID), ("scopeDigest", String(repeating: "e", count: 64)),
            ("helperBundleID", "org.example.other"), ("helperVersion", "2.0"), ("transferGroupID", "group.other.fixture")
        ] {
            let bytes = try f.changedNested("binding", field: field, value: value)
            XCTAssertNoThrow(try HelperTransferDTO.decodeCallback(bytes))
            let adapter = f.adapter(readCallback: { _ in bytes }, readManifest: { _ in
                XCTFail("Mismatched binding cannot choose a manifest")
                return f.manifest
            })
            await expect(.staleGeneration, fixture: f) { _ = try await adapter.receive(f.successURL) }
        }
        let bytes = try f.changedNested("manifest", field: "backupRecordID", value: wrongID)
        let adapter = f.adapter(readCallback: { _ in bytes })
        await expect(.staleGeneration, fixture: f) { _ = try await adapter.receive(f.successURL) }
        let count = await f.owner.count
        XCTAssertEqual(count, 0)
    }

    func testManifestReadbackMustMatchDigestCountAndArtifactKind() async throws {
        let f = try CallbackFixture()
        let bad = try [
            ArtifactRef(id: .init(digest: .init(digest: CallbackFixture.digest(99)), kind: .init("backup-manifest")),
                        byteCount: f.manifest.byteCount, storageReferenceID: UUID()),
            ArtifactRef(id: f.manifest.id, byteCount: f.manifest.byteCount + 1, storageReferenceID: UUID()),
            ArtifactRef(id: .init(digest: f.manifest.id.digest, kind: .init("ipa")),
                        byteCount: f.manifest.byteCount, storageReferenceID: UUID())
        ]
        for wrong in bad {
            let adapter = f.adapter(readManifest: { _ in wrong })
            await expect(.integrityFailure, fixture: f) { _ = try await adapter.receive(f.successURL) }
        }
        let count = await f.owner.count
        XCTAssertEqual(count, 0)
        _ = try await f.adapter().receive(f.successURL)
    }

    func testFailureSignalMissingResultAndStorageErrorLeavePendingAttemptIntact() async throws {
        let f = try CallbackFixture()
        let failure = f.adapter(readCallback: { _ in
            XCTFail("A negative wakeup must not read or consume a receipt")
            return nil
        })
        let absent = f.adapter(readCallback: { _ in nil })
        for (adapter, url) in [(failure, f.failureURL), (absent, f.successURL)] {
            let result = await expect(.unknownOutcome, fixture: f) { _ = try await adapter.receive(url) }
            XCTAssertEqual(result?.classification.effectCertainty, .unknown)
            XCTAssertEqual(result?.classification.recoveryAction, .reconcileEffect)
        }
        let broken = f.adapter(readManifest: { _ in throw CallbackStorageFixtureError() })
        await expect(.persistenceFailure, fixture: f) { _ = try await broken.receive(f.successURL) }
        let count = await f.owner.count
        XCTAssertEqual(count, 0)
        _ = try await f.adapter().receive(f.successURL)
    }

    func testCurrentOwnerGenerationCancellationAndExpiryAreCheckedAfterReads() async throws {
        let revokedFixture = try CallbackFixture()
        let revoked = revokedFixture.adapter(readManifest: { _ in
            await revokedFixture.owner.revoke()
            return revokedFixture.manifest
        })
        await expect(.staleGeneration, fixture: revokedFixture) { _ = try await revoked.receive(revokedFixture.successURL) }

        let expiredFixture = try CallbackFixture()
        let expired = expiredFixture.adapter(readManifest: { _ in
            expiredFixture.clock.expireWire()
            return expiredFixture.manifest
        })
        await expect(.deadlineExceeded, fixture: expiredFixture) { _ = try await expired.receive(expiredFixture.successURL) }

        let cancelledFixture = try CallbackFixture()
        let cancelled = cancelledFixture.adapter(readCallback: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return cancelledFixture.bytes
        })
        let cancelledFailure = await Task { () -> Failure? in
            do { _ = try await cancelled.receive(cancelledFixture.successURL); return nil }
            catch { return error as? Failure }
        }.value
        XCTAssertEqual(cancelledFailure?.code, .cancelled)

        for fixture in [revokedFixture, expiredFixture, cancelledFixture] {
            let count = await fixture.owner.count
            XCTAssertEqual(count, 0)
        }
    }

    func testConcurrentDuplicateCannotRedispatchAnInFlightCallback() async throws {
        let pause = CallbackPause()
        let f = try CallbackFixture(pause: pause)
        let adapter = f.adapter()
        let first = Task { try await adapter.receive(f.successURL) }
        await pause.waitUntilEntered()
        await expect(.staleGeneration, fixture: f) { _ = try await adapter.receive(f.successURL) }
        await pause.resume()
        let receipt = try await first.value
        XCTAssertEqual(receipt.callbackID, f.wire.callbackID)
        let count = await f.owner.count
        XCTAssertEqual(count, 1)
    }

    func testLostOrMismatchedAcknowledgementRequiresReconciliationWithoutReplay() async throws {
        for behavior in [CallbackFixtureOwner.Mode.loseReply, .wrongReply] {
            let f = try CallbackFixture(mode: behavior)
            let adapter = f.adapter()
            let uncertain = await expect(.unknownOutcome, fixture: f) { _ = try await adapter.receive(f.successURL) }
            XCTAssertEqual(uncertain?.classification.retry, .afterReconciliation)
            await expect(.staleGeneration, fixture: f) { _ = try await adapter.receive(f.successURL) }
            let count = await f.owner.count
            XCTAssertEqual(count, 1)
        }
    }

    func testPostSubmissionAuthorityChangeCannotPublishLateAcknowledgement() async throws {
        let pause = CallbackPause()
        let f = try CallbackFixture(pause: pause)
        let adapter = f.adapter()
        let first = Task { try await adapter.receive(f.successURL) }
        await pause.waitUntilEntered()
        await f.owner.revoke()
        await pause.resume()
        await expect(.unknownOutcome, fixture: f) { _ = try await first.value }
        let count = await f.owner.count
        XCTAssertEqual(count, 1)
    }

    @discardableResult
    private func expect(_ code: FailureCode, fixture: CallbackFixture, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async -> Failure? {
        do {
            try await body()
            XCTFail("Expected typed callback failure", file: file, line: line)
            return nil
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            XCTAssertEqual(failure?.scope, fixture.plan.scope, file: file, line: line)
            XCTAssertEqual(failure?.operationID, fixture.plan.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure?.attemptID, fixture.plan.operation.attemptID, file: file, line: line)
            for diagnostic in [String(describing: error), String(reflecting: error), error.localizedDescription] {
                XCTAssertFalse(diagnostic.contains("private-sentinel"), file: file, line: line)
                XCTAssertFalse(diagnostic.contains(fixture.plan.helperNonce.uuidString), file: file, line: line)
                XCTAssertFalse(diagnostic.contains(fixture.request.binding.transferGroupID), file: file, line: line)
            }
            return failure
        }
    }
}

private struct CallbackFixture: Sendable {
    let clock = CallbackFixtureClock()
    let plan: BackupPlan
    let request: HelperTransferDTO.Request
    let wire: HelperTransferDTO.Callback
    let manifest: ArtifactRef
    let bytes: Data
    let owner: CallbackFixtureOwner
    let intake: BackupResultCallback
    let successURL: URL
    let failureURL: URL

    init(mode: CallbackFixtureOwner.Mode = .accept, pause: CallbackPause? = nil) throws {
        successURL = try XCTUnwrap(URL(string: "bystore://appbackupresponse/success"))
        failureURL = try XCTUnwrap(URL(string: "bystore://appbackupresponse/failure"))
        let installed = InstalledAppID(UUID())
        let device = DeviceID(UUID())
        let key = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("org.example.installed"))
        let scope = try Scope(installationID: .init(UUID()), accountID: .init(UUID()), teamID: .init("FIXTUREBAK"),
                              deviceID: device, appID: .installed(key))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 2),
                                             team: .init(rawValue: 3), device: .init(rawValue: 4))
        let previous = try InstalledApplicationRevision(rawValue: 5)
        let selection = try SelectionContext(scope: scope, selectedApplications: [.installed(id: installed, key: key, revision: previous)],
            configurationRevision: .init(rawValue: 9), generations: generations, interactionPolicy: .foreground,
            deadline: .init(instant: .init(uptimeNanoseconds: 200)))
        let target = try InstalledApplicationRecord(installedApplicationID: installed, key: key, revision: previous, scope: scope,
            mainBundlePath: .init(rawValue: "Payload/Fixture.app"), originalMainBundleID: .init("org.example.original"),
            extensions: [], appGroups: [], releaseID: nil, artifactID: nil, manifestID: nil, signer: nil, profileBindings: [],
            version: "1.0", build: "1", installedAt: Date(timeIntervalSince1970: 1), activity: .active,
            evidence: .init(level: .independentlyObserved))
        let helper = try BackupHelperIdentity(effectiveBundleID: .init("org.example.helper"), version: "1.0",
                                              artifact: Self.artifact(2, kind: "ipa", bytes: 42))
        let intent = try BackupRequest(kind: .manual, target: target, originalPayload: Self.artifact(1, kind: "ipa", bytes: 40),
                                       helper: helper, roots: [.documents, .library], sourceManifest: nil)
        let recordID = BackupRecordID(UUID())
        let plan = try BackupPlan(request: intent, selection: selection, operation: operation,
            planVersion: .init(revision: 1, digest: Self.digest(3)), reservedBackupRecordID: recordID,
            helperNonce: UUID(), expectedTransferRootID: UUID(), issuedAt: clock.now())
        self.plan = plan
        let binding = try HelperTransferDTO.Binding(installationID: scope.installationID.rawValue, scopeDigest: Self.digest(4).hex,
            helperBundleID: helper.effectiveBundleID.rawValue, helperVersion: helper.version, transferGroupID: "group.private.fixture",
            transferRootID: plan.expectedTransferRootID, operationID: operation.operationID.rawValue,
            attemptID: operation.attemptID.rawValue, nonce: plan.helperNonce, expiresAtMilliseconds: 5_000)
        request = .init(binding: binding, action: .backup, backupRecordID: recordID.rawValue)
        manifest = try Self.artifact(5, kind: "backup-manifest", bytes: 57)
        wire = try .init(binding: binding, callbackID: UUID(), manifest: .init(backupRecordID: recordID.rawValue,
            digest: manifest.id.digest.digest.hex, byteCount: manifest.byteCount))
        bytes = try HelperTransferDTO.encode(wire)
        let owner = CallbackFixtureOwner(mode: mode, pause: pause, clock: clock)
        self.owner = owner
        intake = BackupResultCallback(plan: plan, clock: clock, revalidate: { try await owner.check($0) },
                                      acceptHelper: { try await owner.accept($0) })
    }

    var response: HelperResponse {
        HelperResponse(callbackID: wire.callbackID, operation: plan.operation, helperNonce: plan.helperNonce,
            backupID: .init(recordID: plan.reservedBackupRecordID, manifestDigest: .init(digest: manifest.id.digest.digest)),
            scope: plan.scope, generations: plan.generations, manifestReceipt: manifest)
    }

    func adapter(readCallback: (@Sendable (BackupPlan) async throws -> Data?)? = nil,
                 readManifest: (@Sendable (BackupPlan) async throws -> ArtifactRef)? = nil) -> BackupCallbackAdapter {
        BackupCallbackAdapter(intake: intake, request: request, currentBinding: { request.binding },
            nowMilliseconds: clock.milliseconds,
            readCallback: readCallback ?? { plan in XCTAssertEqual(plan, self.plan); return bytes },
            readManifest: readManifest ?? { plan in XCTAssertEqual(plan, self.plan); return manifest })
    }

    func changedTopLevel(_ field: String, value: Any) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        object[field] = value
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func changedNested(_ group: String, field: String, value: Any) throws -> Data {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var nested = try XCTUnwrap(object[group] as? [String: Any])
        nested[field] = value
        return try changedTopLevel(group, value: nested)
    }

    static func digest(_ value: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: value, count: 32))
    }

    private static func artifact(_ value: UInt8, kind: String, bytes: UInt64) throws -> ArtifactRef {
        try ArtifactRef(id: .init(digest: .init(digest: digest(value)), kind: .init(kind)),
                        byteCount: bytes, storageReferenceID: UUID())
    }
}

private actor CallbackFixtureOwner {
    enum Mode: Sendable { case accept, loseReply, wrongReply }
    let mode: Mode
    let pause: CallbackPause?
    let clock: CallbackFixtureClock
    private(set) var count = 0
    private var current = true

    init(mode: Mode, pause: CallbackPause?, clock: CallbackFixtureClock) {
        self.mode = mode
        self.pause = pause
        self.clock = clock
    }

    func revoke() { current = false }

    func check(_ plan: BackupPlan) throws {
        if !current {
            throw Failure(classification: .init(domain: .authorization, code: .staleGeneration, phase: .observing,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope)
        }
    }

    func accept(_ response: HelperResponse) async throws -> HelperReceipt {
        count += 1
        await pause?.block()
        switch mode {
        case .accept:
            return try HelperReceipt(response: response, acceptedAt: clock.now())
        case .loseReply:
            throw CallbackStorageFixtureError()
        case .wrongReply:
            let wrong = HelperResponse(callbackID: UUID(), operation: response.operation, helperNonce: response.helperNonce,
                backupID: response.backupID, scope: response.scope, generations: response.generations,
                manifestReceipt: response.manifestReceipt)
            return try HelperReceipt(response: wrong, acceptedAt: clock.now())
        }
    }
}

private final class CallbackFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var wall: UInt64 = 4_000

    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 100) }
    func milliseconds() -> UInt64 { lock.withLock { wall } }
    func expireWire() { lock.withLock { wall = 5_000 } }
}

private actor CallbackPause {
    private var entered = false
    private var released = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func block() async {
        entered = true
        arrival?.resume()
        arrival = nil
        if !released { await withCheckedContinuation { waiting = $0 } }
    }

    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { arrival = $0 } }
    }

    func resume() {
        released = true
        waiting?.resume()
        waiting = nil
    }
}

private struct CallbackStorageFixtureError: Error, CustomStringConvertible {
    var description: String { "private-sentinel" }
}
