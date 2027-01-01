import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTDEV0034Tests: XCTestCase {
    func testExactIPAAndBundleRequireStagedBytesAndFreshInstalledSlot() async throws {
        for kind in [DeviceCapability.ipaInstall, .bundleInstall] {
            let f = try CommandFixture(kind)
            let result = try await f.submit()
            try result.validate(for: f.binding.intent, currentScope: f.scope, currentGenerations: f.generations)
            XCTAssertEqual(result.evidence, .readBackVerified)
            guard case .effect(let receipt) = result.result else { return XCTFail() }
            XCTAssertEqual(receipt.certainty, .confirmed)
            XCTAssertEqual(receipt.serviceGeneration, f.binding.lease.serviceGeneration)
            XCTAssertNil(receipt.evidence.actualDigest)
            XCTAssertEqual(f.events, ["submit", "query", "release"])
        }
    }

    func testRemovalRequiresAnEmptyTargetedLookup() async throws {
        let f = try CommandFixture(.appRemove)
        let removed = try await f.submit(read: .absent)
        XCTAssertEqual(removed.evidence, .readBackVerified)
        let stillInstalled = try CommandFixture(.appRemove)
        let retained = try await stillInstalled.submit()
        try assertReceipt(retained, .partial, stillInstalled)
    }

    func testInvalidEffectiveIdentifiersNeverReachTheService() async throws {
        for id in ["private.fixture\0another", "private.fixture\nother", "private." + String(repeating: "a", count: 248)] {
            let f = try CommandFixture(.appRemove, identifier: id)
            await fails(.invalidInput) { try await f.submit() }
            XCTAssertEqual(f.events, ["release"])
        }
    }

    func testMaximumIdentifierAndDuplicateProxyCallbackStaySingleUse() async throws {
        let f = try CommandFixture(.appRemove, identifier: "private." + String(repeating: "a", count: 247))
        let result = try await f.submit(read: .absent, replay: true)
        XCTAssertEqual(result.evidence, .readBackVerified)
        XCTAssertEqual(f.events, ["submit", "query", "release"])
    }

    func testMissingAndForeignStageRejectBeforeBorrow() async throws {
        let f = try CommandFixture(.ipaInstall)
        let other = try CommandFixture(.ipaInstall)
        for stage in [nil, try other.stage()] {
            await fails(.staleGeneration) { try await f.submit(stage: .some(stage)) }
        }
        XCTAssertEqual(f.events, ["release", "release"])
    }

    func testProgressLostMalformedAndNegativeNeverConfirmOrRetry() async throws {
        for terminal in [IDeviceCommands.Terminal.progress, .lost, .malformed] {
            let f = try CommandFixture(.ipaInstall)
            await fails(.unknownOutcome, .unknown) { try await f.submit(terminal) }
            XCTAssertEqual(f.events, ["submit", "release"])
        }
        let f = try CommandFixture(.appRemove)
        let reply = try await f.submit(.rejected(-9))
        try assertReceipt(reply, .unknown, f)
        XCTAssertEqual(reply.backendCode, -9)
        XCTAssertEqual(f.events, ["submit", "release"])
    }

    func testWrongIdentityStaleOrFailedLookupRetainsAcknowledgement() async throws {
        for mode in [CommandFixture.Read.foreign, .stale, .failed] {
            let f = try CommandFixture(.bundleInstall)
            try assertReceipt(try await f.submit(read: mode), .unknown, f)
        }
        for mode in [CommandFixture.Read.absent, .wrongBuild] {
            let f = try CommandFixture(.ipaInstall)
            try assertReceipt(try await f.submit(read: mode), .partial, f)
        }
    }

    func testStaleBindingAndDeadlineCannotDispatch() async throws {
        let f = try CommandFixture(.appRemove)
        let other = try CommandFixture(.appRemove)
        await fails(.staleGeneration) { try await f.submit(current: { other.binding }) }
        await fails(.deadlineExceeded) { try await f.submit(expire: true) }
        XCTAssertFalse(f.events.contains("submit"))
    }

    func testPostSubmissionGenerationChangeAndDeadlineRequireReconciliation() async throws {
        let f = try CommandFixture(.ipaInstall)
        let other = try CommandFixture(.ipaInstall)
        await fails(.staleGeneration, .unknown) {
            try await f.submit(current: { f.events.contains("submit") ? other.binding : f.binding })
        }
        XCTAssertEqual(f.events, ["submit", "release"])
        let expired = try CommandFixture(.appRemove)
        await fails(.unknownOutcome, .unknown) {
            try await expired.submit(hook: { expired.move(101) })
        }
    }

    func testCancelledProxyAndUploadDrainEachBorrowOnce() async throws {
        for kind in [DeviceCapability.ipaInstall, .artifactTransfer] {
            let f = try CommandFixture(kind)
            let started = OneShot()
            let finish = DispatchSemaphore(value: 0)
            let hook: @Sendable () -> Void = { started.signal(); finish.wait() }
            let work = Task {
                if kind == .ipaInstall {
                    _ = try await f.submit(hook: hook)
                } else {
                    _ = try await f.write(hook: hook)
                }
            }
            await started.wait()
            work.cancel()
            XCTAssertFalse(f.events.contains("release"))
            finish.signal()
            await fails(.unknownOutcome, .unknown) { try await work.value }
            XCTAssertEqual(f.events, [kind == .ipaInstall ? "submit" : "write", "release"])
        }
    }

    func testBoundedAFCWriteAndShortAcknowledgementCannotReplay() async throws {
        let f = try CommandFixture(.artifactTransfer)
        let accepted = try await f.write(count: 2, retry: true)
        XCTAssertEqual(accepted, 2)
        XCTAssertEqual(f.events, ["write", "release"])
        let exact = try await f.write(count: 4, retry: true)
        XCTAssertEqual(exact, 4)
        await fails(.integrityFailure, .unknown) { try await f.write(count: 5) }
        await fails(.invalidInput) { try await f.write(initialOffset: 1) }
        await fails(.invalidInput) { try await f.write(size: 1_048_577) }
        XCTAssertEqual(f.events.filter { $0 == "write" }.count, 3)
    }

    func testNoProfileDispatchAndRedactedEvidence() async throws {
        let f = try CommandFixture(.profileInstall)
        await fails(.unavailable) { try await f.submit() }
        XCTAssertEqual(f.events, ["release"])
        let install = try CommandFixture(.ipaInstall)
        let receipt = try await install.submit()
        let text = "\(install.binding) \(String(reflecting: receipt))"
        XCTAssertFalse(text.contains("private.fixture"))
        XCTAssertFalse(text.contains(install.device.rawValue.uuidString))
    }

    private func assertReceipt(_ result: DeviceObservation, _ certainty: EffectCertainty,
                               _ f: CommandFixture) throws {
        XCTAssertEqual(result.evidence, .serviceCompleted)
        guard case .effect(let receipt) = result.result else { return XCTFail() }
        XCTAssertEqual(receipt.certainty, certainty)
        XCTAssertEqual(receipt.effectID, f.binding.intent.effectID)
        XCTAssertEqual(receipt.subjectIDs, f.binding.command.subjectIDs)
    }

    private func fails<T>(_ code: FailureCode, _ certainty: EffectCertainty = .unavailable,
                          _ body: () async throws -> T) async {
        do { _ = try await body(); XCTFail("Expected failure") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertEqual(failure.effectCertainty, certainty)
            XCTAssertFalse("\(failure) \(String(reflecting: failure))".contains("private.fixture"))
        } catch { XCTFail("Expected attributed device failure") }
    }
}

private final class OneShot: @unchecked Sendable {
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

private final class CommandFixture: @unchecked Sendable, MonotonicClock {
    enum Read { case match, absent, foreign, stale, wrongBuild, failed }
    private let lock = NSLock()
    private var ticks: UInt64 = 10
    private var items: [String] = []
    var events: [String] { lock.withLock { items } }
    func record(_ item: String) { lock.withLock { items.append(item) } }
    func move(_ time: UInt64) { lock.withLock { ticks = time } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }

    let device = DeviceID(rawValue: UUID())
    let scope: Scope
    let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 1),
                                         device: .init(rawValue: 2), pairing: .init(rawValue: 3))
    let binding: IDeviceCommandBinding
    let target: InstalledApplicationKey
    let artifact: ArtifactID
    let name: DeviceStagingName
    let lookup: IDeviceQuerySelection

    init(_ kind: DeviceCapability, identifier: String = "private.fixture") throws {
        let installation = InstallationID(rawValue: UUID())
        scope = try Scope(installationID: installation, accountID: .init(rawValue: UUID()), deviceID: device)
        target = .init(deviceID: device, effectiveBundleID: .init(identifier))
        let op = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let context = DeviceRequestContext(operation: op, scope: scope, generations: generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let hash = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let session = NativeSessionBinding(scope: scope, id: UUID(), configuration: .init(
            scope: try .init(installationID: installation, deviceID: device), schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .usb, endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1),
            backendArtifact: hash)
        let bundle = kind == .bundleInstall
        artifact = ArtifactID(digest: .init(digest: hash), kind: .init(bundle ? "bundle" : "ipa"))
        name = try DeviceStagingName(op.operationID.rawValue.uuidString + "-" + op.attemptID.rawValue.uuidString
                                     + (bundle ? ".app" : ".ipa"))
        let desired = try DeviceVersionTarget(version: "2.0", build: "41")
        let command: DeviceCommand
        let effectKind: OperationEffectKind
        switch kind {
        case .profileInstall:
            command = .installProfile(target: device, profile: .init(digest: hash), expectedPriorState: .absent)
            effectKind = .profileMutation
        case .artifactTransfer:
            command = .transferArtifact(target: device, artifact: artifact, remoteStagingName: name, expectedByteCount: 4)
            effectKind = .artifactWrite
        case .appRemove:
            command = .removeApplication(application: target, expectedPriorState: .present(revision: 1, digest: hash))
            effectKind = .deviceRemove
        default:
            command = bundle ? .installBundle(application: target, artifact: artifact, expectedPriorState: .absent,
                remoteStagingName: name, expectedByteCount: 4, desiredVersion: desired)
                : .installIPA(application: target, artifact: artifact, expectedPriorState: .absent,
                    remoteStagingName: name, expectedByteCount: 4, desiredVersion: desired)
            effectKind = .deviceInstall
        }
        let request = try Self.request(kind, context, hash)
        let intent = OperationEffectIntent(operationID: op.operationID, effectID: .init(rawValue: UUID()),
            attemptID: op.attemptID, planVersion: .init(revision: 1, digest: hash), kind: effectKind,
            scope: scope, generations: generations, subjectIDs: command.subjectIDs, desiredDigest: command.desiredDigest,
            priorDigest: command.expectedPriorDigest, deadline: context.deadline, requiresObservation: true)
        binding = try .init(request: request.0, lease: request.1, session: session, command: command,
            submitted: OperationEffect(restoring: intent, status: .submitted, certainty: .unknown, receipt: nil, observation: nil))
        lookup = try .init(request: context, lease: Self.request(.installedAppQuery, context, hash).1, session: session)
    }

    static func request(_ kind: DeviceCapability, _ context: DeviceRequestContext, _ hash: SHA256Digest)
        throws -> (CapabilityRequest, DeviceLease) {
        let service = DeviceServiceID(kind == .artifactTransfer ? "com.apple.afc" : "com.apple.mobile.installation_proxy")
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
            osBuild: "fixture", deviceFamily: "phone", protocolKind: .lockdown, route: .usb, service: service, featureVariant: "fixture")
        let device = try XCTUnwrap(context.scope.deviceID)
        let request = try CapabilityRequest(target: device, capability: kind, key: key, context: context)
        let now = MonotonicInstant(uptimeNanoseconds: 1)
        let capability = try CapabilitySnapshot(target: device, capability: kind, key: key, status: .qualified(.init(rawValue: UUID())),
            generations: context.generations, observedAt: now, expiresAt: context.deadline.instant)
        return try (request, DeviceLease(id: UUID(), request: request, capability: capability,
            serviceGeneration: .init(serviceID: service, generation: .init(rawValue: 4)),
            expiresAt: context.deadline.instant, now: now))
    }

    func stage() throws -> IDeviceCommands.Stage? {
        let original = binding.intent
        guard original.kind == .deviceInstall else { return nil }
        let transfer = DeviceCommand.transferArtifact(target: device, artifact: artifact, remoteStagingName: name, expectedByteCount: 4)
        let intent = OperationEffectIntent(operationID: original.operationID, effectID: .init(rawValue: UUID()),
            attemptID: original.attemptID, planVersion: original.planVersion, kind: .artifactWrite, scope: scope,
            generations: generations, subjectIDs: transfer.subjectIDs, desiredDigest: transfer.desiredDigest,
            deadline: original.deadline, requiresObservation: true)
        let observation = Observation(id: .init(rawValue: UUID()), operationID: original.operationID, effectID: intent.effectID,
            scope: scope, generations: generations, serviceGeneration: .init(serviceID: .init("com.apple.afc"), generation: .init(rawValue: 3)),
            subjectIDs: transfer.subjectIDs, observedAt: Date(timeIntervalSince1970: 1), evidence: .init(level: .independentlyObserved,
                expectedDigest: transfer.desiredDigest, actualDigest: transfer.desiredDigest))
        return try .init(transfer: transfer, effect: OperationEffect(restoring: intent, status: .observed,
            certainty: .confirmed, receipt: nil, observation: observation), session: binding.session)
    }

    private func owner<H: Sendable>(_ handle: H) async throws -> NativeHandleOwner<H> {
        let context = try NativeOwnerContext(deviceID: device, generations: generations,
            serviceGeneration: binding.lease.serviceGeneration, session: binding.session)
        let result = await NativeHandleOwner.acquire(context: context, executor: try NativeBlockingExecutor(deviceID: device),
            deadline: binding.intent.deadline, clock: self,
            allocator: .init(allocate: { .success(handle) }, release: { _ in self.record("release"); return nil }))
        guard case .acquired(let owner) = result else { throw binding.failure(.unavailable) }
        return owner
    }

    func submit(_ terminal: IDeviceCommands.Terminal = .complete, read: Read = .match, stage: IDeviceCommands.Stage?? = nil,
                current: IDeviceCommandBinding.Current? = nil, expire: Bool = false, replay: Bool = false,
                hook: @escaping @Sendable () -> Void = {}) async throws -> DeviceObservation {
        let service = try await owner(IDeviceCommands.Proxy { command, _ in
            XCTAssertEqual(command, self.binding.command)
            self.record("submit")
            hook()
            return terminal
        })
        let commands = IDeviceCommands(binding: binding, current: current ?? { self.binding }, clock: self, date: Date.init)
        if expire { move(101) }
        do {
            let result = try await commands.perform(proxy: service, stage: stage ?? self.stage()) { _ in
                self.record("query")
                if read == .failed { throw self.binding.failure(.transportFailure) }
                if read != .stale { self.move(20) }
                let key = read == .foreign ? InstalledApplicationKey(deviceID: self.device,
                    effectiveBundleID: .init("foreign.private.fixture")) : self.target
                let evidence = RedactedEvidence(level: .independentlyObserved)
                let apps: [InstalledApplicationSnapshot] = try read == .absent ? [] : [
                    .init(key: key, version: "2.0", build: read == .wrongBuild ? "42" : "41", evidence: evidence)]
                let subjects: [EvidenceSubjectID] = [.device(self.device)] + apps.map { .installedApplication($0.key) }
                let value = try DeviceQueryObservation(id: .init(rawValue: UUID()), operation: self.binding.lease.operation,
                    scope: self.scope, generations: self.generations, observedAt: self.now(), subjectIDs: subjects,
                    value: .installedApplications(apps), evidence: evidence)
                return try (self.lookup, DeviceObservation(result: .query(value), observedSubjects: subjects,
                                                           backendCode: nil, evidence: .readBackVerified))
            }
            if replay {
                do {
                    _ = try await commands.perform(proxy: service, stage: nil) { _ in
                        XCTFail("Repeated readback")
                        throw self.binding.failure(.unavailable)
                    }
                    XCTFail("Repeated submission")
                } catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            }
            _ = await service.close()
            return result
        } catch { _ = await service.close(); throw error }
    }

    func write(count: UInt64 = 4, retry: Bool = false, initialOffset: UInt64 = 0, size: Int = 4,
               hook: @escaping @Sendable () -> Void = {}) async throws -> UInt64 {
        let input = try ArtifactLease(id: UUID(), artifact: .init(id: artifact, byteCount: 4, storageReferenceID: UUID()),
            operation: binding.lease.operation, scope: scope, generations: generations, deadline: binding.intent.deadline, issuedAt: now())
        let file = try await owner(IDeviceCommands.File(artifact: input, name: name, path: nil, length: 4,
            write: { _, _ in self.record("write"); hook(); return .success(count) }))
        let commands = IDeviceCommands(binding: binding, current: { self.binding }, clock: self, date: Date.init)
        do {
            let value = try await commands.write(Data(repeating: 8, count: size), path: nil, offset: initialOffset,
                                                 source: input, file: file)
            if retry {
                do {
                    _ = try await commands.write(Data([9]), path: nil, offset: count, source: input, file: file)
                    XCTFail("Replayed retired stream")
                } catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            }
            _ = await file.close()
            return value
        } catch { _ = await file.close(); throw error }
    }
}
