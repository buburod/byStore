import ByStoreDomain
@testable import ByStoreInfrastructure
import struct CryptoKit.SHA256
import Foundation
import XCTest

final class BSTDEV0038Tests: XCTestCase {
    func testMainAndExtensionInstallRequireIndependentUUIDAndDigest() async throws {
        for widget in [false, true] {
            let f = try ProfileFixture(widget: widget)
            let result = try await f.submit(replay: true)
            try verify(result, .confirmed, f)
            XCTAssertEqual(f.events, ["list", "free", "install", "list", "free", "close"])
        }
    }

    func testRemovalRequiresTheSameUUIDAndDigestBeforeAndAbsenceAfter() async throws {
        let f = try ProfileFixture(remove: true)
        try verify(try await f.submit(), .confirmed, f)
        XCTAssertEqual(f.events, ["list", "free", "remove", "list", "free", "close"])
        let retained = try ProfileFixture(remove: true, mode: .unchanged)
        try verify(try await retained.submit(), .partial, retained)
    }

    func testWrongBytesSizeAndUnexpectedRemovalPayloadFailBeforeBorrow() async throws {
        for bytes in [Data(), Data([1]), Data(count: 1_048_577)] {
            let f = try ProfileFixture()
            await fails(.invalidInput) { try await f.submit(override: bytes) }
            XCTAssertEqual(f.events, ["close"])
        }
        let f = try ProfileFixture(remove: true)
        await fails(.invalidInput) { try await f.submit(override: f.bytes) }
        XCTAssertEqual(f.events, ["close"])
    }

    func testWrongDeviceAndChangedAssignmentNeverMutate() async throws {
        let f = try ProfileFixture()
        let other = try ProfileFixture()
        await fails(.staleGeneration) { try await f.submit(assignment: other.assignment) }
        XCTAssertEqual(f.events, ["close"])
        let changed = try ProfileFixture(mode: .changedBefore)
        await fails(.staleGeneration) { try await changed.submit() }
        XCTAssertEqual(changed.events, ["list", "free", "close"])
    }

    func testRemovalRequiresPriorRevisionAndCompleteInventory() async throws {
        for mode in [ProfileFixture.Mode.wrongUUID, .wrongRevision, .absentBefore, .duplicateBefore] {
            let f = try ProfileFixture(remove: true, mode: mode)
            await fails(mode == .duplicateBefore ? .integrityFailure : .staleGeneration) { try await f.submit() }
            XCTAssertEqual(f.events, ["list", "free", "close"])
        }
        let occupied = try ProfileFixture(mode: .presentBefore)
        await fails(.staleGeneration) { try await occupied.submit() }
        XCTAssertFalse(occupied.events.contains("install"))
    }

    func testProfileFromOtherOperationAndExpiredTrustAreRejected() async throws {
        let f = try ProfileFixture()
        let other = try ProfileFixture()
        await fails(.invalidInput) { try await f.submit(replacing: other.candidate) }
        XCTAssertEqual(f.events, ["close"])
        let expired = try ProfileFixture(mode: .expiredProfile)
        do {
            _ = try await expired.submit()
            XCTFail("Expired assignment")
        } catch let failure as Failure {
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }
        XCTAssertEqual(expired.events, ["close"])
    }

    func testMissingProfileIsPartialAfterAcknowledgement() async throws {
        let f = try ProfileFixture(mode: .unchanged)
        try verify(try await f.submit(), .partial, f)
        XCTAssertEqual(f.events.filter { $0 == "install" }.count, 1)
    }

    func testInstallRejectsMismatchedProfileUUIDBeforeSubmission() async throws {
        let f = try ProfileFixture(mode: .wrongUUID)
        await fails(.invalidInput) { try await f.submit() }
        XCTAssertEqual(f.events, ["close"])
    }

    func testIncompleteStaleAndUnavailableReadbackCannotConfirm() async throws {
        for mode in [ProfileFixture.Mode.duplicateAfter, .staleTime, .unavailable, .changedAfter] {
            let f = try ProfileFixture(mode: mode)
            try verify(try await f.submit(), .unknown, f)
            XCTAssertEqual(f.events.last, "close")
        }
    }

    func testShortAndErrorStatusReleaseTheMatchingErrorOnce() async throws {
        let short = try ProfileFixture(mode: .short)
        await fails(.unknownOutcome, .unknown) { try await short.submit() }
        XCTAssertEqual(short.events, ["list", "free", "install", "free-error", "close"])
        let rejected = try ProfileFixture(remove: true, mode: .error)
        let result = try await rejected.submit()
        try verify(result, .unknown, rejected)
        XCTAssertEqual(result.backendCode, -9)
        XCTAssertEqual(rejected.events, ["list", "free", "remove", "free-error", "close"])
    }

    func testTimeoutBeforeAndAfterSubmissionHaveDifferentCertainty() async throws {
        let early = try ProfileFixture(mode: .expireBefore)
        await fails(.deadlineExceeded) { try await early.submit() }
        XCTAssertEqual(early.events, ["close"])
        let late = try ProfileFixture(mode: .expire)
        await fails(.unknownOutcome, .unknown) { try await late.submit() }
        XCTAssertEqual(late.events, ["list", "free", "install", "close"])
    }

    func testCancellationDrainsOwnedServiceWithoutSecondDispatch() async throws {
        let f = try ProfileFixture(mode: .pause)
        let task = Task { try await f.submit() }
        await f.started.wait()
        task.cancel()
        XCTAssertEqual(f.events, ["list", "free", "install"])
        f.resume.signal()
        await fails(.unknownOutcome, .unknown) { try await task.value }
        XCTAssertEqual(f.events, ["list", "free", "install", "close"])
    }

    private func verify(_ result: DeviceObservation, _ certainty: EffectCertainty, _ f: ProfileFixture) throws {
        let intent = f.binding.intent
        try result.validate(for: intent, currentScope: intent.scope, currentGenerations: intent.generations)
        guard case .effect(let receipt) = result.result else { return XCTFail() }
        XCTAssertEqual(receipt.certainty, certainty)
        XCTAssertEqual(receipt.effectID, intent.effectID)
        XCTAssertEqual(receipt.subjectIDs, intent.subjectIDs)
        XCTAssertEqual(receipt.evidence.actualDigest, certainty == .confirmed && !f.remove ? f.assignment.profileID.digest : nil)
        XCTAssertEqual(result.evidence, certainty == .confirmed ? .readBackVerified : .serviceCompleted)
        let text = "\(result) \(String(reflecting: result)) \(f.binding)"
        XCTAssertFalse(text.contains(f.assignment.profileUUID.uuidString))
        XCTAssertFalse(text.contains("private.fixture"))
    }

    private func fails<T>(_ code: FailureCode, _ certainty: EffectCertainty = .unavailable,
                          _ body: () async throws -> T) async {
        do { _ = try await body(); XCTFail("Unverified effect accepted") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertEqual(failure.effectCertainty, certainty)
            XCTAssertFalse("\(failure) \(String(reflecting: failure))".contains("private.fixture"))
        } catch { XCTFail("Missing typed failure") }
    }
}

private final class ProfileFixture: @unchecked Sendable, MonotonicClock {
    enum Mode {
        case match, expiredProfile, unchanged, wrongUUID, wrongRevision, presentBefore, absentBefore, duplicateBefore, duplicateAfter
        case staleTime, changedBefore, changedAfter, unavailable, short, error, expireBefore, expire, pause
    }

    let mode: Mode
    let remove: Bool
    let candidate: ProfileCandidate
    let bytes: Data
    let assignment: InstalledProfileBinding
    let binding: IDeviceCommandBinding
    let lookup: IDeviceQuerySelection
    let started = ProfileSignal()
    let resume = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var ticks: UInt64 = 10
    private var calls: [String] = []
    var events: [String] { lock.withLock { calls } }
    func record(_ event: String) { lock.withLock { calls.append(event) } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func expire() { lock.withLock { ticks = 101 } }

    init(remove: Bool = false, widget: Bool = false, mode: Mode = .match) throws {
        self.mode = mode
        self.remove = remove
        bytes = try XCTUnwrap(Data(base64Encoded: Self.profileFixture))
        let hash = try SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let profile = ProfileID(digest: hash)
        let team = AccountTeamKey(accountID: .init(UUID()), appleTeamID: .init("PRIVATE"))
        let app = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init("private.fixture"))
        let scope = try Scope(installationID: .init(UUID()), accountID: team.accountID, teamID: team.appleTeamID,
                              deviceID: app.deviceID, appID: .installed(app))
        let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 2), team: .init(rawValue: 3),
            device: .init(rawValue: 4), pairing: .init(rawValue: 5))
        let op = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let context = DeviceRequestContext(operation: op, scope: scope, generations: generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let path = try BundleRelativePath(rawValue: "Payload/Fixture.app")
        let name: EffectiveBundleID = widget ? .init("private.fixture.widget") : app.effectiveBundleID
        let target = try BundleTarget(path: widget ? .init(rawValue: path.rawValue + "/PlugIns/Widget.appex") : path,
            kind: widget ? .appExtension : .application, parentPath: widget ? path : nil,
            originalBundleID: .init(name.rawValue), effectiveBundleID: name, entitlements: .init(entries: []))
        let key = SigningIdentityKey(certificateID: .init(digest: hash), keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: hash), accountTeam: team)
        let identity = try IdentitySelection(identityID: .init(UUID()), signingKey: key, keyOwner: .team(team),
            keyGenerations: .init(account: generations.account, team: generations.team),
            policy: .init(use: .appleService, requiresTrustedIssuer: false, requiresPositiveRevocationEvidence: false,
                          maximumRevocationEvidenceAgeSeconds: nil))
        let uuid = try XCTUnwrap(UUID(uuidString: "715A76D6-7514-4B57-AD90-7C61BF746E25"))
        assignment = try .init(scope: .init(scope: scope, generations: generations), application: app,
            device: .init(rawValue: "Private-Device"), target: target, profileID: profile,
            profileUUID: mode == .wrongUUID ? UUID() : uuid, identity: identity, certificateID: key.certificateID,
            revision: .init(rawValue: 1))
        // Controlled M07 verification evidence for the existing synthetic CMS digest.
        let profileInput = try ProfileInput(referenceID: UUID(), expectedDigest: profile, scope: assignment.scope,
                                           operation: op, deadline: context.deadline)
        let metadata = try ProvisioningProfile(profileID: profile, profileUUID: uuid, accountTeam: team,
            bundlePattern: .exact(target.effectiveBundleID), createdAt: Date(timeIntervalSince1970: 1),
            expiresAt: Date(timeIntervalSince1970: mode == .expiredProfile ? 3 : 200),
            certificateIDs: [key.certificateID], deviceIdentifiers: [assignment.device], appGroups: [],
            capabilities: [], entitlements: .init(entries: []), signatureTrust: .cryptographicallyVerified,
            trustEvidence: .init(profileID: profile, evidenceLevel: .cryptographicallyVerified,
                                 verifiedAt: Date(timeIntervalSince1970: 2)))
        candidate = try ProfileCandidate(input: profileInput, target: target, profile: metadata, at: .init(uptimeNanoseconds: 1))
        let command = remove ? DeviceCommand.removeProfile(target: app.deviceID, profile: profile,
            expectedPriorState: .present(revision: mode == .wrongRevision ? 2 : 1, digest: hash))
            : .installProfile(target: app.deviceID, profile: profile, expectedPriorState: .absent)
        let intent = OperationEffectIntent(operationID: op.operationID, effectID: .init(rawValue: UUID()), attemptID: op.attemptID,
            planVersion: .init(revision: 1, digest: hash), kind: .profileMutation, scope: scope, generations: generations,
            subjectIDs: command.subjectIDs, desiredDigest: command.desiredDigest, priorDigest: command.expectedPriorDigest,
            deadline: context.deadline, requiresObservation: true)
        let session = NativeSessionBinding(scope: scope, id: UUID(), configuration: .init(
            scope: try .init(installationID: scope.installationID, deviceID: app.deviceID), schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .usb, endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: hash)
        let service = DeviceServiceID("com.apple.misagent")
        let capabilityKey = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
            osBuild: "fixture", deviceFamily: "phone", protocolKind: .lockdown, route: .usb, service: service, featureVariant: "fixture")
        func request(_ kind: DeviceCapability) throws -> (CapabilityRequest, DeviceLease) {
            let request = try CapabilityRequest(target: app.deviceID, capability: kind, key: capabilityKey, context: context)
            let now = MonotonicInstant(uptimeNanoseconds: 1)
            let cap = try CapabilitySnapshot(target: app.deviceID, capability: kind, key: capabilityKey,
                status: .qualified(.init(rawValue: UUID())), generations: generations, observedAt: now, expiresAt: context.deadline.instant)
            return try (request, DeviceLease(id: UUID(), request: request, capability: cap,
                serviceGeneration: .init(serviceID: service, generation: .init(rawValue: 1)),
                expiresAt: context.deadline.instant, now: now))
        }
        let selected = try request(command.requiredCapability)
        binding = .init(request: selected.0, lease: selected.1, session: session, command: command,
            submitted: try .init(restoring: intent, status: .submitted, certainty: .unknown, receipt: nil, observation: nil))
        lookup = try .init(request: context, lease: request(.profileList).1, session: session)
    }

    func submit(override: Data? = nil, assignment other: InstalledProfileBinding? = nil,
                replay: Bool = false, replacing: ProfileCandidate? = nil) async throws -> DeviceObservation {
        let lease = binding.lease
        let native = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
            serviceGeneration: lease.serviceGeneration, session: binding.session)
        let result = await NativeHandleOwner<IDeviceQueryHandle>.acquire(context: native,
            executor: try NativeBlockingExecutor(deviceID: lease.target), deadline: binding.intent.deadline, clock: self,
            allocator: .init(allocate: { .success(.init(pointer: OpaquePointer(Unmanaged.passRetained(self).toOpaque()))) },
                release: { handle in Self.fixture(handle.pointer).record("close")
                    Unmanaged<ProfileFixture>.fromOpaque(UnsafeRawPointer(handle.pointer)).release()
                    return nil }))
        guard case .acquired(let owner) = result else { throw binding.failure(.deadlineExceeded) }
        if mode == .expireBefore { expire() }
        let queries = IDeviceQueries(profiles: owner, abi: Self.list, clock: self, current: { _ in self.lookup })
        let adapter = IDeviceProfileAdapter(assignment: other ?? assignment, binding: binding, service: owner,
            abi: Self.change, current: {
                if (self.mode == .changedBefore && self.events.contains("list")) ||
                    (self.mode == .changedAfter && self.events.filter({ $0 == "list" }).count == 2) {
                    throw self.binding.failure(.staleGeneration)
                }
                return (self.assignment, self.binding)
            }, inventory: {
                if self.mode == .unavailable && self.events.contains("install") { throw self.binding.failure(.unavailable) }
                return try await queries.observe(.profiles, selection: self.lookup)
            }, clock: self, date: { Date(timeIntervalSince1970: 50) })
        let input = override ?? (remove ? nil : bytes)
        do {
            let receipt = try await adapter.perform(profileBytes: input, candidate: remove ? nil : (replacing ?? candidate))
            if replay {
                do { _ = try await adapter.perform(profileBytes: input, candidate: remove ? nil : (replacing ?? candidate)); XCTFail("Dispatched twice") }
                catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            }
            _ = await owner.close()
            return receipt
        } catch { _ = await owner.close(); throw error }
    }

    private static func fixture(_ handle: OpaquePointer?) -> ProfileFixture {
        Unmanaged<ProfileFixture>.fromOpaque(UnsafeRawPointer(handle!)).takeUnretainedValue()
    }

    private func reply(_ call: String) -> OpaquePointer? {
        record(call)
        if mode == .pause { started.signal(); resume.wait() }
        if mode == .expire { expire() }
        return mode == .error || mode == .short ? OpaquePointer(Unmanaged.passRetained(self).toOpaque()) : nil
    }

    private static let change = IDeviceProfileAdapter.ABI(install: { handle, bytes, count in
        let f = ProfileFixture.fixture(handle)
        XCTAssertEqual(Data(bytes: bytes!, count: count), f.bytes)
        return f.reply("install")
    }, remove: { handle, uuid in
        let f = ProfileFixture.fixture(handle)
        XCTAssertEqual(String(cString: uuid!), f.assignment.profileUUID.uuidString)
        return f.reply("remove")
    }, errorCode: { ProfileFixture.fixture($0).mode == .short ? 0 : -9 },
       releaseError: { pointer in
           ProfileFixture.fixture(pointer).record("free-error")
           Unmanaged<ProfileFixture>.fromOpaque(UnsafeRawPointer(pointer!)).release()
       })

    private final class ResultRows {
        let owner: ProfileFixture
        let profile: NSData
        let count: Int

        init(_ fixture: ProfileFixture) {
            owner = fixture
            profile = fixture.bytes as NSData
            let after = fixture.events.contains("list")
            let mode = fixture.mode
            if after {
                count = mode == .duplicateAfter ? 2 : (fixture.remove == (mode == .unchanged) ? 1 : 0)
            } else {
                count = mode == .duplicateBefore ? 2 : ((fixture.remove && mode != .absentBefore) || mode == .presentBefore ? 1 : 0)
            }
        }

        static func get(_ result: OpaquePointer?) -> ResultRows {
            Unmanaged<ResultRows>.fromOpaque(UnsafeRawPointer(result!)).takeUnretainedValue()
        }
    }

    private static let list = IDeviceQueryABI(apps: { _, _, _, _, _ in XCTFail(); return nil },
        profiles: { handle, _, out in
            let f = ProfileFixture.fixture(handle)
            out?.pointee = OpaquePointer(Unmanaged.passRetained(ResultRows(f)).toOpaque())
            f.record("list")
            f.lock.withLock { if f.mode != .staleTime { f.ticks += 1 } }
            return nil
        }, count: { ResultRows.get($0).count }, item: { result, index, bytes, count in
            let rows = ResultRows.get(result)
            guard index < rows.count else { return false }
            bytes?.pointee = rows.profile.bytes.assumingMemoryBound(to: UInt8.self)
            count?.pointee = rows.profile.length
            return true
        }, errorCode: { _ in -1 }, releaseResult: { result in
            ResultRows.get(result).owner.record("free")
            Unmanaged<ResultRows>.fromOpaque(UnsafeRawPointer(result!)).release()
        }, releaseError: { _ in XCTFail() })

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

private final class ProfileSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false
    private var continuation: CheckedContinuation<Void, Never>?
    func signal() {
        lock.withLock {
            ready = true
            continuation?.resume()
            continuation = nil
        }
    }
    func wait() async {
        await withCheckedContinuation { wait in
            lock.withLock {
                if ready { wait.resume() } else { continuation = wait }
            }
        }
    }
}
