import ByStoreDomain
import CryptoKit
import Foundation
import XCTest
@testable import ByStoreInfrastructure

@MainActor
final class BSTDEV0005Tests: XCTestCase {
    func testExactInstalledReadbackUsesScopeAndNeverInfersSigner() async throws {
        let fixture = try ReadbackFixture()
        let native = QueryNativeFixture(rows: [[try fixture.row()]])
        let (queries, owner) = try await fixture.prepare(native)
        let readback = try await queries.observe(fixture.query, selection: fixture.selection)
        XCTAssertEqual(readback.installed, [.init(key: fixture.target, version: "2.0", build: "41")])
        XCTAssertTrue(readback.isComplete)
        XCTAssertEqual(readback.observation.scope, fixture.request.scope)
        XCTAssertEqual(readback.observation.operation, fixture.request.operation)
        XCTAssertEqual(readback.observation.generations, fixture.request.generations)
        XCTAssertEqual(readback.observation.subjectIDs, [.device(fixture.device), .installedApplication(fixture.target)])
        let observed = try readback.completeObservation()
        XCTAssertEqual(observed.evidence, .readBackVerified)
        guard case .installedApplications(let apps) = readback.observation.value else {
            return XCTFail("Expected installed app observation")
        }
        let app = try XCTUnwrap(apps.first)
        XCTAssertEqual(app.key, fixture.target)
        XCTAssertNil(app.evidence.actualDigest)
        XCTAssertNil(app.evidence.expectedDigest)
        XCTAssertEqual(native.events, ["apps:synthetic.private.application", "result-free"])
        assertRedacted(readback, [fixture.target.effectiveBundleID.rawValue, "private-signer"])
        _ = await owner.close()
        XCTAssertEqual(native.events.last, "service-free")
    }

    func testDuplicateUnrequestedMalformedAndOversizeRepliesFailAndFreeExactOwner() async throws {
        let fixture = try ReadbackFixture()
        let valid = try fixture.row()
        let other = try fixture.row(identifier: "synthetic.private.unrequested")
        let replies: [[Data]] = [[valid, valid], [other], [Data([0x42])], [Data(repeating: 0x41, count: 4_097)]]
        for rows in replies {
            let native = QueryNativeFixture(rows: [rows], cleanupFailure: true)
            let (queries, owner) = try await fixture.prepare(native)
            await assertFailure(.integrityFailure, fixture) {
                try await queries.observe(fixture.query, selection: fixture.selection)
            }
            let cleanup = await owner.close()
            XCTAssertEqual(cleanup.failures.map(\.code), [.persistenceFailure])
            XCTAssertEqual(native.events, ["apps:synthetic.private.application", "result-free", "service-free"])
        }
    }

    func testUnknownAndForeignScopeNeverBorrowService() async throws {
        let fixture = try ReadbackFixture()
        let native = QueryNativeFixture(rows: [[]])
        let (queries, owner) = try await fixture.prepare(native)
        let foreign = InstalledApplicationKey(deviceID: .init(rawValue: UUID()), effectiveBundleID: fixture.target.effectiveBundleID)
        let foreignQuery = try DeviceQuery.installedApplications(.init(keys: [foreign]))
        await assertFailure(.invalidInput, fixture) { try await queries.observe(foreignQuery, selection: fixture.selection) }
        await assertFailure(.unavailable, fixture) { try await queries.observe(.diagnostics, selection: fixture.selection) }
        XCTAssertEqual(native.events, [])
        _ = await owner.close()
    }

    func testCompleteAndPartialProfileReadbackPreserveExactContainerDigest() async throws {
        let fixture = try ReadbackFixture(capability: .profileList)
        let profile = try XCTUnwrap(Data(base64Encoded: Self.profileFixture))
        let malformed = Data("private-malformed-profile-contents".utf8)
        let expected = try ProfileID(digest: SHA256Digest(bytes: Data(SHA256.hash(data: profile))))
        let partialID = try ProfileID(digest: SHA256Digest(bytes: Data(SHA256.hash(data: malformed))))
        let native = QueryNativeFixture(rows: [[profile], [malformed, profile], [profile, profile]])
        let (queries, owner) = try await fixture.prepare(native)
        let complete = try await queries.observe(.profiles, selection: fixture.selection)
        XCTAssertTrue(complete.isComplete)
        let fixtureUUID = try XCTUnwrap(UUID(uuidString: "715A76D6-7514-4B57-AD90-7C61BF746E25"))
        XCTAssertEqual(complete.profiles, [.init(uuid: fixtureUUID, id: expected)])
        XCTAssertEqual(try complete.completeObservation().observedSubjects, [.device(fixture.device), .profile(expected)])

        let partial = try await queries.observe(.profiles, selection: fixture.selection)
        XCTAssertFalse(partial.isComplete)
        XCTAssertEqual(Set(partial.profiles), [.init(uuid: fixtureUUID, id: expected), .init(uuid: nil, id: partialID)])
        XCTAssertThrowsError(try partial.completeObservation()) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
            XCTAssertEqual(($0 as? Failure)?.effectCertainty, .partial)
        }
        let ambiguous = try await queries.observe(.profiles, selection: fixture.selection)
        XCTAssertFalse(ambiguous.isComplete)
        XCTAssertEqual(ambiguous.profiles.count, 2)
        assertRedacted(partial, [fixtureUUID.uuidString, "private-malformed-profile-contents"])
        XCTAssertEqual(native.events, ["profiles", "result-free", "profiles", "result-free", "profiles", "result-free"])
        _ = await owner.close()
    }

    func testNativeDeadlineAndPostAwaitStalenessKeepOriginalFailureAndReleaseResult() async throws {
        let fixture = try ReadbackFixture()
        let timeout = QueryNativeFixture(rows: [[]], nativeCode: 109, cleanupFailure: true)
        let (queries, owner) = try await fixture.prepare(timeout)
        await assertFailure(.deadlineExceeded, fixture) { try await queries.observe(fixture.query, selection: fixture.selection) }
        XCTAssertEqual(timeout.events, ["apps:synthetic.private.application", "result-free", "error-free", "service-free"])
        _ = await owner.close()

        let native = QueryNativeFixture(rows: [[try fixture.row()]])
        let feed = ReadbackSelectionFeed(fixture.selection, alternate: fixture.changedSession())
        let (staleQueries, staleOwner) = try await fixture.prepare(native, current: { _ in await feed.next() })
        await assertFailure(.staleGeneration, fixture) {
            try await staleQueries.observe(fixture.query, selection: fixture.selection)
        }
        XCTAssertEqual(native.events, ["apps:synthetic.private.application", "result-free"])
        _ = await staleOwner.close()
    }

    func testCancellationBeforeReadAndInPostReadFenceNeverPublishes() async throws {
        let fixture = try ReadbackFixture()
        let native = QueryNativeFixture(rows: [[try fixture.row()]])
        let fence = ReadbackFence(fixture.selection)
        let (queries, owner) = try await fixture.prepare(native, current: { _ in await fence.next() })
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await queries.observe(fixture.query, selection: fixture.selection)
        }
        await assertFailure(.cancelled, fixture) { try await preCancelled.value }
        XCTAssertEqual(native.events, [])

        let inFlight = Task { try await queries.observe(fixture.query, selection: fixture.selection) }
        await fence.waitForPostRead()
        inFlight.cancel()
        await fence.resume()
        await assertFailure(.cancelled, fixture) { try await inFlight.value }
        XCTAssertEqual(native.events, ["apps:synthetic.private.application", "result-free"])
        _ = await owner.close()
    }

    func testLostInstallAcknowledgementReturnsOnlyExactChangedSlotIdentity() async throws {
        let fixture = try ReadbackFixture()
        let native = QueryNativeFixture(rows: [[], [try fixture.row()], [try fixture.row(build: nil)]])
        let (queries, owner) = try await fixture.prepare(native)
        let before = try await queries.observe(fixture.query, selection: fixture.selection)
        let submittedAt = MonotonicInstant(uptimeNanoseconds: 20_000_000)
        fixture.clock.move(30_000_000)
        let after = try await queries.observe(fixture.query, selection: fixture.selection)
        let (command, effect) = try fixture.install()
        let reconciliation = try await queries.reconcileInstall(effect, command: command, before: before,
            after: after, submittedAt: submittedAt)
        guard case .installedIdentityObserved(let verified) = reconciliation else {
            return XCTFail("Expected observed OS slot after final acknowledgement was lost")
        }
        XCTAssertEqual(verified.key, fixture.target)
        XCTAssertEqual(verified.version, "2.0")
        XCTAssertEqual(verified.build, "41")
        XCTAssertNil(after.observation.evidence.actualDigest)
        XCTAssertTrue(effect.isUnresolved)

        fixture.clock.move(40_000_000)
        let missingBuild = try await queries.observe(fixture.query, selection: fixture.selection)
        let insufficient = try await queries.reconcileInstall(effect, command: command, before: before,
            after: missingBuild, submittedAt: submittedAt)
        guard case .unresolved = insufficient else { return XCTFail("Missing build cannot reconstitute an install receipt") }

        await assertFailure(.staleGeneration, fixture) {
            try await queries.reconcileInstall(effect, command: command, before: before, after: after,
                submittedAt: .init(uptimeNanoseconds: 50_000_000))
        }
        _ = await owner.close()
    }

    func testPreexistingIdenticalSlotDoesNotResolveLostAcknowledgement() async throws {
        let fixture = try ReadbackFixture()
        let row = try fixture.row()
        let native = QueryNativeFixture(rows: [[row], [row]])
        let (queries, owner) = try await fixture.prepare(native)
        let before = try await queries.observe(fixture.query, selection: fixture.selection)
        fixture.clock.move(30_000_000)
        let after = try await queries.observe(fixture.query, selection: fixture.selection)
        let (command, effect) = try fixture.install(prior: .present(revision: 1, digest: nil))
        let outcome = try await queries.reconcileInstall(effect, command: command, before: before,
            after: after, submittedAt: .init(uptimeNanoseconds: 20_000_000))
        guard case .unresolved = outcome else { return XCTFail("An unchanged app slot cannot prove a new install") }
        _ = await owner.close()
    }

    private func assertFailure<T>(_ code: FailureCode, _ fixture: ReadbackFixture,
                                  file: StaticString = #filePath, line: UInt = #line,
                                  _ check: () async throws -> T) async {
        do {
            _ = try await check()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.request.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, fixture.request.operation.attemptID, file: file, line: line)
            assertRedacted(failure, [fixture.device.rawValue.uuidString, fixture.target.effectiveBundleID.rawValue],
                           file: file, line: line)
        } catch {
            XCTFail("Expected typed, redacted failure", file: file, line: line)
        }
    }

    private func assertRedacted<T>(_ value: T, _ privateValues: [String],
                                   file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for privateValue in privateValues {
                XCTAssertFalse(text.contains(privateValue), file: file, line: line)
            }
        }
    }

    /// Signed CMS fixture with synthetic metadata and an ephemeral test certificate.
    private static let profileFixture = [
        "MIIDmAYJKoZIhvcNAQcCoIIDiTCCA4UCAQExDTALBglghkgBZQMEAgEwggFHBgkqhkiG9w0BBwGgggE4BIIBNDw/eG1sIHZl",
        "cnNpb249IjEuMCIgZW5jb2Rpbmc9IlVURi04Ij8+CjwhRE9DVFlQRSBwbGlzdCBQVUJMSUMgIi0vL0FwcGxlLy9EVEQgUExJ",
        "U1QgMS4wLy9FTiIgImh0dHA6Ly93d3cuYXBwbGUuY29tL0RURHMvUHJvcGVydHlMaXN0LTEuMC5kdGQiPgo8cGxpc3QgdmVy",
        "c2lvbj0iMS4wIj48ZGljdD4KPGtleT5VVUlEPC9rZXk+PHN0cmluZz43MTVBNzZENi03NTE0LTRCNTctQUQ5MC03QzYxQkY3",
        "NDZFMjU8L3N0cmluZz4KPGtleT5OYW1lPC9rZXk+PHN0cmluZz5wcml2YXRlLXRlc3QtcHJvZmlsZTwvc3RyaW5nPgo8L2Rp",
        "Y3Q+PC9wbGlzdD4KoIIBfTCCAXkwggEgoAMCAQICFHxS6jSLRSGpDowkljANt6y87LE/MAoGCCqGSM49BAMCMCMxITAfBgNV",
        "BAMMGGJ5U3RvcmUgUmVhZGJhY2sgRml4dHVyZTAeFw0yNjEyMjUxOTMxNTlaFw0yNjEyMjYxOTMxNTlaMCMxITAfBgNVBAMM",
        "GGJ5U3RvcmUgUmVhZGJhY2sgRml4dHVyZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABAPf3w+Vxfl+IEosesI2dfKsbJKP",
        "USCB8HCJ0++fReNmti7C2bOZYBMo+8hO2moTQQse6ApZ/iUNts+1IhSY0I+jMjAwMB0GA1UdDgQWBBSL/fohYvITkJGs3NDS",
        "QF4ptJSYIjAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCICcC7PAoxzrVeEgu2nGuu9nlfFsF0HzmcHyVnIQv",
        "Z/+SAiAA+MfnA5l7AsU1Ygx9ecpnNTKYjAQwO2gAuf7pQ27yujGBpDCBoQIBATA7MCMxITAfBgNVBAMMGGJ5U3RvcmUgUmVh",
        "ZGJhY2sgRml4dHVyZQIUfFLqNItFIakOjCSWMA23rLzssT8wCwYJYIZIAWUDBAIBMAoGCCqGSM49BAMCBEYwRAIgcqOu1zJ4",
        "Ym+rKHrWecRtULU9s86qVJkAtSR5c+++ZyACIEiqS09UMH/X/TRg73jnGo709m0WNbK6LjMPN2DSCvx8"
    ].joined()
}

private struct ReadbackFixture: Sendable {
    let clock = QueryReadbackClock()
    let selection: IDeviceQuerySelection
    let query: DeviceQuery
    let target: InstalledApplicationKey
    let device: DeviceID

    var request: DeviceRequestContext { selection.request }

    init(capability: DeviceCapability = .installedAppQuery) throws {
        let installation = InstallationID(rawValue: UUID())
        device = DeviceID(rawValue: UUID())
        let scope = try Scope(installationID: installation, accountID: .init(rawValue: UUID()), deviceID: device)
        let ownerScope = try Scope(installationID: installation, deviceID: device)
        target = .init(deviceID: device, effectiveBundleID: .init("synthetic.private.application"))
        query = try capability == .profileList ? .profiles : .installedApplications(.init(keys: [target]))
        let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 1),
                                             device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100_000_000))
        let request = DeviceRequestContext(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
                                            scope: scope, generations: generations, deadline: deadline)
        let digest = try SHA256Digest(bytes: Data(repeating: 0x42, count: 32))
        let service = DeviceServiceID(capability == .profileList ? "com.apple.misagent" : "com.apple.mobile.installation_proxy")
        let capabilityKey = try CapabilityKey(backend: .init(identifier: "idevice", revision: "synthetic-fixture"),
            artifactDigest: digest, osBuild: "fixture-build", deviceFamily: "fixture-device", protocolKind: .lockdown,
            route: .usb, service: service, featureVariant: "readback")
        let capRequest = try CapabilityRequest(target: device, capability: capability, key: capabilityKey, context: request)
        let snapshot = try CapabilitySnapshot(target: device, capability: capability, key: capabilityKey,
            status: .qualified(.init(rawValue: UUID())), generations: generations, observedAt: clock.now(), expiresAt: deadline.instant)
        let lease = try DeviceLease(id: UUID(), request: capRequest, capability: snapshot,
            serviceGeneration: .init(serviceID: service, generation: .init(rawValue: 4)),
            expiresAt: deadline.instant, now: clock.now())
        let session = NativeSessionBinding(scope: scope, id: UUID(),
            configuration: .init(scope: ownerScope, schemaVersion: 1, revision: .init(rawValue: 1)), route: .usb,
            endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: digest)
        selection = .init(request: request, lease: lease, session: session)
    }

    func row(identifier: String = "synthetic.private.application", build: String? = "41") throws -> Data {
        var entry = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": "2.0", "SignerIdentity": "private-signer"]
        entry["CFBundleVersion"] = build
        return try PropertyListSerialization.data(fromPropertyList: entry, format: .binary, options: 0)
    }

    func changedSession() -> IDeviceQuerySelection {
        let old = selection.session
        return .init(request: request, lease: selection.lease,
            session: .init(scope: old.scope, id: old.id, configuration: old.configuration, route: old.route,
                           endpoint: old.endpoint, routeGeneration: .init(rawValue: 2),
                           providerGeneration: old.providerGeneration, backendArtifact: old.backendArtifact))
    }

    func prepare(_ native: QueryNativeFixture, current: IDeviceQueries.Current? = nil) async throws
        -> (IDeviceQueries, NativeHandleOwner<IDeviceQueryHandle>) {
        let context = try NativeOwnerContext(deviceID: device, generations: request.generations,
            serviceGeneration: selection.lease.serviceGeneration, session: selection.session)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let acquisition = await NativeHandleOwner.acquire(context: context, executor: executor,
            deadline: request.deadline, clock: clock, allocator: NativeHandleAllocator<IDeviceQueryHandle>(
                allocate: { .success(.init(pointer: OpaquePointer(Unmanaged.passRetained(native).toOpaque()))) },
                release: { handle in
                    let fixture = Unmanaged<QueryNativeFixture>.fromOpaque(UnsafeRawPointer(handle.pointer)).takeRetainedValue()
                    return fixture.releaseService()
                }))
        guard case .acquired(let owner) = acquisition else { throw ReadbackFixtureError.acquisition }
        let selected = selection
        let queries = IDeviceQueries(applications: query == .profiles ? nil : owner,
            profiles: query == .profiles ? owner : nil, abi: QueryNativeFixture.abi, clock: clock,
            current: current ?? { _ in selected })
        return (queries, owner)
    }

    func install(prior: DeviceExpectedPriorState = .absent) throws -> (DeviceCommand, OperationEffect) {
        let artifact = try ArtifactID(digest: .init(digest: .init(bytes: Data(repeating: 0x37, count: 32))), kind: .init("ipa"))
        let command = try DeviceCommand.installIPA(application: target, artifact: artifact,
            expectedPriorState: prior, remoteStagingName: .init("synthetic.ipa"), expectedByteCount: 1_024,
            desiredVersion: .init(version: "2.0", build: "41"))
        let intent = OperationEffectIntent(operationID: request.operation.operationID, effectID: .init(rawValue: UUID()),
            attemptID: request.operation.attemptID, planVersion: .init(revision: 1, digest: artifact.digest.digest),
            kind: .deviceInstall, scope: request.scope, generations: request.generations, subjectIDs: command.subjectIDs,
            desiredDigest: command.desiredDigest, priorDigest: command.expectedPriorDigest,
            deadline: request.deadline, requiresObservation: true)
        return (command, try OperationEffect(restoring: intent, status: .unknown, certainty: .unknown, receipt: nil, observation: nil))
    }
}

private enum ReadbackFixtureError: Error { case acquisition }

private final class QueryReadbackClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 10_000_000
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func move(_ time: UInt64) { lock.withLock { ticks = time } }
}

private actor ReadbackSelectionFeed {
    private let original: IDeviceQuerySelection
    private let alternate: IDeviceQuerySelection
    private var read = false
    init(_ original: IDeviceQuerySelection, alternate: IDeviceQuerySelection) {
        self.original = original
        self.alternate = alternate
    }

    func next() -> IDeviceQuerySelection {
        if read { return alternate }
        read = true
        return original
    }
}

private actor ReadbackFence {
    private let selection: IDeviceQuerySelection
    private var firstRead = true
    private var waiting: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?
    init(_ selection: IDeviceQuerySelection) { self.selection = selection }

    func next() async -> IDeviceQuerySelection {
        if firstRead {
            firstRead = false
        } else {
            await withCheckedContinuation { continuation in
                paused = continuation
                waiting?.resume()
                waiting = nil
            }
        }
        return selection
    }

    func waitForPostRead() async {
        if paused != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func resume() {
        paused?.resume()
        paused = nil
    }
}

private final class QueryNativeFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [[Data]]
    private var calls: [String] = []
    private let nativeCode: Int32?
    private let cleanupFailure: Bool

    init(rows: [[Data]], nativeCode: Int32? = nil, cleanupFailure: Bool = false) {
        replies = rows
        self.nativeCode = nativeCode
        self.cleanupFailure = cleanupFailure
    }

    var events: [String] { lock.withLock { calls } }

    private func record(_ event: String) { lock.withLock { calls.append(event) } }

    func releaseService() -> Failure? {
        record("service-free")
        guard cleanupFailure else { return nil }
        return Failure(classification: .init(domain: .persistence, code: .persistenceFailure, phase: .cleaning,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }

    private func respond(_ event: String, _ out: UnsafeMutablePointer<OpaquePointer?>?) -> OpaquePointer? {
        guard let out else { return nil }
        let payload = lock.withLock {
            calls.append(event)
            return replies.isEmpty ? [] : replies.removeFirst()
        }
        out.pointee = OpaquePointer(Unmanaged.passRetained(QueryNativeBuffer(fixture: self, payload: payload)).toOpaque())
        return nativeCode.map { OpaquePointer(Unmanaged.passRetained(QueryNativeError(fixture: self, code: $0)).toOpaque()) }
    }

    static let abi = IDeviceQueryABI(apps: { handle, ids, count, _, out in
        guard let handle, let ids else { return nil }
        let fixture = Unmanaged<QueryNativeFixture>.fromOpaque(UnsafeRawPointer(handle)).takeUnretainedValue()
        let names = String(decoding: UnsafeBufferPointer(start: ids, count: count), as: UTF8.self)
        return fixture.respond("apps:\(names)", out)
    }, profiles: { handle, _, out in
        guard let handle else { return nil }
        let fixture = Unmanaged<QueryNativeFixture>.fromOpaque(UnsafeRawPointer(handle)).takeUnretainedValue()
        return fixture.respond("profiles", out)
    }, count: { result in
        guard let result else { return 0 }
        return Unmanaged<QueryNativeBuffer>.fromOpaque(UnsafeRawPointer(result)).takeUnretainedValue().rows.count
    }, item: { result, index, outBytes, outLength in
        guard let result, let outBytes, let outLength else { return false }
        let buffer = Unmanaged<QueryNativeBuffer>.fromOpaque(UnsafeRawPointer(result)).takeUnretainedValue()
        guard buffer.rows.indices.contains(index) else { return false }
        outBytes.pointee = UnsafePointer(buffer.rows[index].bytes)
        outLength.pointee = buffer.rows[index].count
        return true
    }, errorCode: { error in
        guard let error else { return 0 }
        return Unmanaged<QueryNativeError>.fromOpaque(UnsafeRawPointer(error)).takeUnretainedValue().code
    }, releaseResult: { result in
        guard let result else { return }
        let buffer = Unmanaged<QueryNativeBuffer>.fromOpaque(UnsafeRawPointer(result)).takeRetainedValue()
        buffer.fixture.record("result-free")
    }, releaseError: { error in
        guard let error else { return }
        let record = Unmanaged<QueryNativeError>.fromOpaque(UnsafeRawPointer(error)).takeRetainedValue()
        record.fixture.record("error-free")
    })
}

private final class QueryNativeBuffer {
    let fixture: QueryNativeFixture
    let rows: [(bytes: UnsafeMutablePointer<UInt8>, count: Int)]
    init(fixture: QueryNativeFixture, payload: [Data]) {
        self.fixture = fixture
        rows = payload.map { data in
            let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, data.count))
            data.copyBytes(to: bytes, count: data.count)
            return (bytes, data.count)
        }
    }

    deinit { for row in rows { row.bytes.deallocate() } }
}

private final class QueryNativeError {
    let fixture: QueryNativeFixture
    let code: Int32
    init(fixture: QueryNativeFixture, code: Int32) {
        self.fixture = fixture
        self.code = code
    }
}
