@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTJIT0002Tests: XCTestCase {
    func testBothProtocolsRequireSeparateDetachAndLiveObservationBeforeCommit() async throws {
        for path in [PairingProtocol.lockdown, .remotePairing] {
            let f = try await DirectFixture(path: path)
            defer { f.files.cleanup() }
            let owner = f.owner()
            let snapshot = try await run(f, owner)
            let issue = await owner.failure
            XCTAssertNil(issue, String(describing: issue?.code))
            XCTAssertEqual(snapshot.state, .succeeded)
            XCTAssertEqual(snapshot.effects.map(\.status), [.observed, .observed])
            XCTAssertEqual(f.log, ["connect", path == .lockdown ? "launch" : "attach",
                                   "release", "detach", "release", "close", "observe"])
            let observation = try await owner.session(f.target.sessionID)
            XCTAssertEqual(observation.effectCertainty, .confirmed)
            XCTAssertEqual(observation.request, f.request)
            assertRedacted([f.target, observation, snapshot])
            f.replaceSession()
            await refuses(.staleGeneration) { _ = try await owner.session(f.target.sessionID) }
        }
    }

    func testCommittedCursorHasExactlyOneTerminalSnapshotAndReplayDoesNotDispatch() async throws {
        let f = try await DirectFixture()
        defer { f.files.cleanup() }
        let owner = f.owner()
        let handle = try await submit(f, owner)
        await owner.drain()
        let restarted = f.owner()
        let snapshot = try await restarted.snapshot(f.id)
        guard snapshot.state == .succeeded else { return XCTFail("No terminal outcome") }
        var events: [CommittedOperationEvent] = []
        for try await event in try await restarted.events(f.id, after: handle.cursor) { events.append(event) }
        XCTAssertEqual(events.compactMap(\.terminalSnapshot), [snapshot])
        XCTAssertEqual(events.last?.committedRevision, snapshot.revision)
        XCTAssertEqual(events.map(\.committedRevision.rawValue), Array((handle.cursor.rawValue + 1)...snapshot.revision.rawValue))
        for try await _ in try await restarted.events(f.id, after: snapshot.revision) { XCTFail("Cursor replayed twice") }
        let duplicate = try await submit(f, restarted)
        XCTAssertEqual(duplicate.cursor, snapshot.revision)
        let cancellation = try await owner.cancel(f.id)
        XCTAssertEqual(cancellation, .alreadyTerminal)
        await refuses(.invalidInput) { _ = try await owner.events(f.id, after: .init(rawValue: UInt64.max)) }
        XCTAssertEqual(f.log.filter { $0 == "connect" }.count, 1)
    }

    func testWrongScopeSessionRequestAndIdempotencyKeyNeverTouchPeer() async throws {
        let f = try await DirectFixture()
        defer { f.files.cleanup() }
        let other = try await DirectFixture()
        defer { other.files.cleanup() }
        let owner = f.owner()
        XCTAssertThrowsError(try DirectDeviceJit.Target(request: f.request, plan: other.target.plan,
            sessionID: f.target.sessionID, generation: f.target.generation))
        await refuses(.conflictingIdentity) { _ = try await owner.submit(f.request, idempotencyKey: .init(UUID())) }
        await refuses(.conflictingIdentity) { _ = try await owner.submit(other.request, idempotencyKey: f.target.plan.requestID) }
        await refuses(.staleGeneration) { _ = try await owner.prerequisites(other.request) }
        await refuses(.invalidInput) { _ = try await owner.session(other.target.sessionID) }
        await refuses(.invalidInput) { _ = try await owner.snapshot(other.id) }
        await refuses(.invalidInput) { _ = try await owner.cancel(other.id) }
        XCTAssertTrue(f.log.isEmpty)
    }

    func testAbsentApplicationDeniedPermissionAndExpiredRequestBlockAdmission() async throws {
        for mode in [DirectFixture.Mode.absent, .denied, .ready] {
            let f = try await DirectFixture(mode)
            defer { f.files.cleanup() }
            if mode == .ready { f.advance(to: 100) }
            let owner = f.owner()
            await refuses(mode == .absent ? .unavailable : mode == .denied ? .userRejected : .deadlineExceeded) {
                _ = try await self.submit(f, owner)
            }
            await refuses(.invalidInput) { _ = try await owner.snapshot(f.id) }
            XCTAssertTrue(f.log.isEmpty)
        }
    }

    func testOnlyEffectFreeConnectionFailureCanRetryThreeTimes() async throws {
        for mode in [DirectFixture.Mode.retry, .exhausted] {
            let f = try await DirectFixture(mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            let snapshot = try await run(f, owner)
            XCTAssertEqual(snapshot.state, mode == .retry ? .succeeded : .failed)
            XCTAssertEqual(f.log.filter { $0 == "connect" }.count, 3)
            XCTAssertEqual(f.log.filter { $0 == "attach" }.count, mode == .retry ? 1 : 0)
        }
    }

    func testCancellationInFlightDrainsOnOriginalConnectionAndObserverDetachDoesNotCancel() async throws {
        try await cancelDuringSubmission(.pause)
    }

    func testCancellationWinningReceiptCASStillDrainsTheOriginalConnection() async throws {
        try await cancelDuringSubmission(.pauseReceipt)
    }

    func testCancellationWinningCleanupAndOutcomeCASPreservesObservedEvidence() async throws {
        try await cancelDuringSubmission(.pauseCleanup)
        try await cancelDuringSubmission(.pauseCommit)
    }

    private func cancelDuringSubmission(_ mode: DirectFixture.Mode) async throws {
        let f = try await DirectFixture(mode)
        defer { f.files.cleanup() }
        let owner = f.owner()
        let handle = try await submit(f, owner)
        let wait = Task { await owner.drain(); f.entered.continuation.finish() }
        defer { f.resume.continuation.finish() }
        var ready = f.entered.stream.makeAsyncIterator()
        guard await ready.next() != nil else { return XCTFail("Did not reach controlled service") }
        for try await first in try await owner.events(f.id, after: handle.cursor) {
            XCTAssertEqual(first.operationID, f.id)
            break
        }
        let active = try await owner.snapshot(f.id)
        XCTAssertFalse(active.cancellationRequested)
        let disposition = try await owner.cancel(f.id)
        XCTAssertEqual(disposition, .awaitingUninterruptibleCall)
        f.resume.continuation.yield(())
        await wait.value
        let result = try await owner.snapshot(f.id)
        XCTAssertTrue(result.cancellationRequested)
        XCTAssertEqual(result.state, .succeeded)
        XCTAssertEqual(result.effects.map(\.status), [.observed, .observed])
        XCTAssertEqual(f.log, ["connect", "attach", "release", "detach", "release", "close", "observe"])
    }

    func testDeniedOrLostReplyNeverTriggersAnotherSubmissionAndPreservesRecovery() async throws {
        for mode in [DirectFixture.Mode.rejected, .disconnect, .detachError] {
            let f = try await DirectFixture(mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            let original = try await run(f, owner)
            XCTAssertEqual(original.state, .recoveryRequired)
            XCTAssertTrue(original.hasUnresolvedEffects)
            XCTAssertEqual(f.log.filter { $0 == "release" }.count, mode == .detachError ? 2 : 1)
            XCTAssertEqual(f.log.last, "close")
            let restarted = f.owner()
            let plan = try await restarted.reconcile(f.id)
            XCTAssertEqual(plan.action, .reconcileEffects)
            XCTAssertEqual(plan.attemptID, original.attemptID)
            XCTAssertEqual(plan.effectIDs, Set(original.effects.filter(\.isUnresolved).map(\.intent.effectID)))
            XCTAssertEqual(plan.committedRevision, original.revision)
            _ = try await submit(f, restarted)
            await restarted.drain()
            XCTAssertEqual(f.log.filter { $0 == "attach" }.count, 1)
            assertRedacted([plan, original])
        }
    }

    func testAcknowledgementIsPartialAndCannotSubstituteForIndependentEvidence() async throws {
        let f = try await DirectFixture(.acknowledgement)
        defer { f.files.cleanup() }
        let owner = f.owner()
        let value = try await run(f, owner)
        XCTAssertEqual(value.state, .recoveryRequired)
        XCTAssertEqual(value.effects.map(\.status), [.acknowledged, .observed])
        let hint = try await owner.session(f.target.sessionID)
        XCTAssertEqual(hint.effectCertainty, .partial)
        XCTAssertEqual(f.log.filter { $0 == "observe" }.count, 2)
    }

    func testLostReadbackReplacementExpiredCallbackAndWrongSessionNeverGrant() async throws {
        for mode in [DirectFixture.Mode.wrongSession, .lostRead, .replaced, .expire] {
            let f = try await DirectFixture(mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            let value = try await run(f, owner)
            XCTAssertEqual(value.state, .recoveryRequired)
            let failure = await owner.failure
            XCTAssertEqual(failure?.code, mode == .expire ? .deadlineExceeded : mode == .lostRead ? .unavailable : .staleGeneration)
            XCTAssertEqual(failure?.effectCertainty, .unknown)
            XCTAssertEqual(f.log.suffix(2), ["close", "observe"])
            XCTAssertEqual(f.log.filter { $0 == "attach" }.count, 1)
            assertRedacted([try XCTUnwrap(failure), value])
        }
    }

    func testCleanupAndPersistenceUncertaintyCannotBecomeAnActiveSession() async throws {
        for mode in [DirectFixture.Mode.closeError, .detachError, .rollback] {
            let f = try await DirectFixture(mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            let result = try await run(f, owner)
            XCTAssertEqual(result.state, .recoveryRequired)
            let issue = await owner.failure
            XCTAssertEqual(issue?.effectCertainty, .unknown)
            if mode == .closeError {
                let cleanup = await owner.cleanupFailure
                XCTAssertEqual(cleanup?.phase, .cleaning)
            }
            let recovered = f.owner()
            await refuses(.unknownOutcome) { _ = try await recovered.session(f.target.sessionID) }
            XCTAssertEqual(f.log.filter { $0 == "close" }.count, 1)
            XCTAssertEqual(f.log.filter { $0 == "connect" }.count, 1)
        }
    }

    func testDiscoveryLeaseCannotAuthorizeDebugServiceOrCreateSubmittedRecord() async throws {
        let f = try await DirectFixture(.wrongService)
        defer { f.files.cleanup() }
        let value = try await run(f, f.owner())
        XCTAssertEqual(value.state, .failed)
        XCTAssertEqual(value.failure?.code, .staleGeneration)
        XCTAssertTrue(value.effects.isEmpty)
        XCTAssertEqual(f.log, ["connect", "close"])
    }

    func testLateReconciliationCannotPublishAfterAuthorityChanges() async throws {
        let f = try await DirectFixture(.staleProposal)
        defer { f.files.cleanup() }
        let owner = f.owner()
        let original = try await run(f, owner)
        XCTAssertEqual(original.state, .recoveryRequired)
        await refuses(.staleGeneration) { _ = try await owner.reconcile(f.id) }
        XCTAssertEqual(f.log.filter { $0 == "connect" }.count, 1)
    }

    func testCancellationWhileOpeningClosesOnlyOnceWithoutSubmitting() async throws {
        let f = try await DirectFixture(.pauseConnect)
        defer { f.files.cleanup() }
        let owner = f.owner()
        _ = try await submit(f, owner)
        let wait = Task { await owner.drain(); f.entered.continuation.finish() }
        defer { f.resume.continuation.finish() }
        var gate = f.entered.stream.makeAsyncIterator()
        guard await gate.next() != nil else { return XCTFail("No pending connection") }
        let first = try await owner.cancel(f.id)
        let second = try await owner.cancel(f.id)
        XCTAssertEqual(first, .awaitingUninterruptibleCall)
        XCTAssertEqual(second, first)
        f.resume.continuation.yield(())
        await wait.value
        let result = try await owner.snapshot(f.id)
        XCTAssertEqual(result.state, .cancelled)
        XCTAssertTrue(result.effects.isEmpty)
        XCTAssertEqual(f.log, ["connect", "close"])
    }

    func testReconciliationRequiresCurrentOwnerEvenAfterRestart() async throws {
        let f = try await DirectFixture(.disconnect)
        defer { f.files.cleanup() }
        let original = try await run(f, f.owner())
        f.replaceSession()
        let restarted = f.owner()
        await refuses(.staleGeneration) { _ = try await restarted.reconcile(f.id) }
        let same = try await restarted.snapshot(f.id)
        XCTAssertEqual(original, same)
    }

    func testShorterLeaseExpiryPreventsNewSubmissionAndKeepsOriginalContext() async throws {
        let f = try await DirectFixture(.shortLease)
        defer { f.files.cleanup() }
        let value = try await run(f, f.owner())
        XCTAssertEqual(value.state, .recoveryRequired)
        XCTAssertEqual(value.effects.last?.status, .intended)
        XCTAssertEqual(f.log, ["connect", "attach", "release", "close"])
    }

    func testLostTerminalReceiptUsesCommittedRestartStateWithoutRepeating() async throws {
        let f = try await DirectFixture(.lostCommit)
        defer { f.files.cleanup() }
        let owner = f.owner()
        let original = try await run(f, owner)
        XCTAssertEqual(original.state, .succeeded)
        let restart = f.owner()
        let handle = try await submit(f, restart)
        XCTAssertEqual(handle.cursor, original.revision)
        XCTAssertEqual(f.log.filter { $0 == "attach" }.count, 1)
    }

    private func submit(_ f: DirectFixture, _ owner: DirectDeviceJit) async throws -> OperationHandle {
        try await owner.submit(f.request, idempotencyKey: f.target.plan.requestID)
    }

    private func run(_ f: DirectFixture, _ owner: DirectDeviceJit) async throws -> OperationSnapshot {
        _ = try await submit(f, owner)
        await owner.drain()
        let failure = await owner.recordingFailure
        XCTAssertNil(failure, String(describing: failure?.code))
        return try await owner.snapshot(f.id)
    }

    private func refuses(_ code: FailureCode, _ body: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do { try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            assertRedacted([failure])
        } catch { XCTFail("Untyped failure", file: file, line: line) }
    }

    private func assertRedacted(_ values: [Any]) {
        for item in values {
            for text in [String(describing: item), String(reflecting: item)] {
                XCTAssertFalse(text.contains("private.direct-fixture"))
                XCTAssertFalse(text.contains("fixture.debug"))
            }
        }
    }
}

/// A controlled developer peer. The actual M10 adapter, M17 journal and cursor
/// run in process. Nothing here opens a connection to a device.
private final class DirectFixture: MonotonicClock, @unchecked Sendable {
    enum Mode: Sendable {
        case wrongService, staleProposal, pauseConnect, pauseReceipt, pauseCleanup, pauseCommit
        case ready, absent, denied, retry, exhausted, rejected, disconnect, detachError, closeError
        case acknowledgement, lostRead, wrongSession, expire, pause, rollback, lostCommit, replaced, shortLease
    }

    private let lock = NSLock()
    private var tick: UInt64 = 10
    private var events: [String] = []
    private var changed = false
    var log: [String] { lock.withLock { events } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: tick) } }
    func note(_ event: String) { lock.withLock { events.append(event) } }
    func replaceSession() { lock.withLock { changed = true } }
    func advance(to value: UInt64? = nil) { lock.withLock { tick = value ?? (tick + 1) } }

    let entered = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()
    let files: ArtifactRepositoryFixture
    let store: PrivateStore
    let target: DirectDeviceJit.Target
    let service: ServiceGenerationReference
    let discovery: ServiceGenerationReference
    let mode: Mode
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    var request: JITRequest { target.request }
    var id: OperationID { target.plan.operationID }

    init(_ mode: Mode = .ready, path: PairingProtocol = .remotePairing) async throws {
        self.mode = mode
        files = try ArtifactRepositoryFixture()
        store = try await files.open()
        let device = DeviceID(UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.private.direct-fixture"))
        let application = try InstalledApplicationRevisionBinding(installedApplicationID: .init(UUID()),
            key: app, revision: .init(rawValue: 1))
        let scope = try Scope(installationID: files.installation, deviceID: device, appID: .installed(app))
        let op = files.newOperation()
        let generations = ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        let context = DeviceRequestContext(operation: op, scope: scope, generations: generations,
                                           deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let hash = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        discovery = .init(serviceID: .init("fixture.process"), generation: .init(rawValue: 7))
        service = .init(serviceID: .init("fixture.debug"), generation: .init(rawValue: 8))
        let key = try Self.key(hash, path, service)
        let capability = try CapabilityRequest(target: device, capability: path == .lockdown ? .debugLaunch : .debugAttach,
                                               key: key, context: context)
        let process = try JITProcessIdentity(deviceID: device, application: application,
            snapshot: .init(bundleID: app.effectiveBundleID, processID: 31, generation: .init(rawValue: 2),
                            evidence: .init(level: .independentlyObserved)),
            processStartObservationID: .init(UUID()), processGeneration: .init(rawValue: 6))
        let request = try JITRequest(context: context, application: application, process: process, protocolKind: path,
            executionPath: .direct, interactionPolicy: .foreground, capabilityRequest: capability,
            requiredServices: [service, discovery])
        let frozen = try FrozenContext(operationID: op.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: generations, deadline: .init(instant: date), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .jit, context: frozen, requestID: XCTUnwrap(op.requestID),
                                    version: .init(revision: 1, digest: hash), deadline: context.deadline)
        target = try .init(request: request, plan: plan, sessionID: .init(UUID()), generation: .init(rawValue: 1))
    }

    private static func key(_ hash: SHA256Digest, _ path: PairingProtocol,
                            _ generation: ServiceGenerationReference) throws -> CapabilityKey {
        try .init(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
                  osBuild: "fixture-build", deviceFamily: "phone", protocolKind: path, route: .usb,
                  service: generation.serviceID, featureVariant: "fixture")
    }

    private func selection(_ kind: DeviceCapability, wrongService: Bool = false) throws -> (CapabilityRequest, CapabilitySnapshot, DeviceLease) {
        let context = request.context
        let generation = kind == .processQuery || wrongService ? discovery : service
        let key = try Self.key(target.plan.version.digest, request.protocolKind, generation)
        let cap = try CapabilityRequest(target: request.deviceID, capability: kind, key: key, context: context)
        let snapshot = try CapabilitySnapshot(target: request.deviceID, capability: kind, key: key,
            status: .qualified(.init(UUID())), generations: context.generations, observedAt: .init(uptimeNanoseconds: 1),
            expiresAt: context.deadline.instant)
        let expires = mode == .shortLease && kind != .processQuery ? MonotonicInstant(uptimeNanoseconds: 50) : context.deadline.instant
        return try (cap, snapshot, DeviceLease(id: UUID(), request: cap, capability: snapshot,
            serviceGeneration: generation, expiresAt: expires, now: now()))
    }

    private func process(_ subjects: [EvidenceSubjectID]) throws -> DeviceObservation {
        let context = request.context
        let value = try DeviceQueryObservation(id: .init(UUID()), operation: context.operation,
            scope: context.scope, generations: context.generations, observedAt: now(), subjectIDs: subjects,
            value: .process(mode == .absent ? nil : request.process.snapshot), evidence: .init(level: .independentlyObserved))
        return try .init(result: .query(value), observedSubjects: subjects, backendCode: nil, evidence: .readBackVerified)
    }

    private func readback() throws -> DeveloperModeAndPermissions.Readback {
        let expiry = request.context.deadline.instant
        let evidence = RedactedEvidence(level: .independentlyObserved)
        func fact(_ kind: DeveloperPrerequisiteKind, _ generation: ServiceGenerationReference? = nil) throws -> DeveloperPrerequisiteFact {
            try .init(kind: kind, state: .satisfied, observationID: .init(UUID()), evidence: evidence,
                generations: request.context.generations, service: generation, observedAt: now(), expiresAt: expiry)
        }
        let facts = try [fact(.deviceUnlocked), fact(.developerModeEnabled), fact(.compatibleDeveloperImage),
                         fact(.trustcacheAvailable), fact(.manifestAvailable)] +
            request.requiredServices.map { try fact(.requiredService($0.serviceID), $0) }
        return try .init(capability: selection(request.capabilityRequest.capability).1, facts: facts,
            permission: .init(request: request, state: mode == .denied ? .notSatisfied : .satisfied,
                              evidence: evidence, observedAt: now(), expiresAt: expiry),
            processLease: selection(.processQuery).2,
            processObservation: process([.device(request.deviceID), .installedApplication(request.application.key)]))
    }

    func owner() -> DirectDeviceJit {
        let journal = OperationJournalStore(store: store, schema: files.schema)
        let outbox = CommittedEventOutbox(journal: journal)
        let permissions = DeveloperModeAndPermissions(clock: self, read: { _ in try self.readback() },
                                                     current: { _ in self.request })
        return DirectDeviceJit(target: target, permissions: permissions, current: { [self] in
            if lock.withLock({ changed }) {
                return try .init(request: request, plan: target.plan, sessionID: target.sessionID, generation: .init(rawValue: 2))
            }
            return target
        }, prepare: { _ in
            XCTFail("Unrequested image preparation")
            throw CocoaError(.fileReadUnknown)
        }, connect: { [self] facts in
            note("connect")
            if mode == .exhausted || (mode == .retry && log.count < 3) {
                throw Failure(classification: .init(domain: .device, code: .transportFailure, phase: .observing,
                    retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .none))
            }
            if mode == .pauseConnect {
                entered.continuation.yield(())
                for await _ in resume.stream { break }
            }
            let entry = try selection(request.capabilityRequest.capability, wrongService: mode == .wrongService)
            let detach = try selection(.detach, wrongService: mode == .wrongService)
            let native = NativeSessionBinding(scope: request.context.scope, id: UUID(), configuration: .init(
                scope: try .init(installationID: files.installation, deviceID: request.deviceID),
                schemaVersion: 1, revision: .init(rawValue: 1)), route: .usb, endpoint: nil,
                routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1),
                backendArtifact: target.plan.version.digest)
            return .init(entry: entry.2, detach: detach.2, perform: { command, lease, submitted in
                let selected = lease == detach.2 ? detach.0 : entry.0
                let binding = IDeviceCommandBinding(request: selected, lease: lease, session: native,
                                                    command: command, submitted: submitted)
                let value = try await self.selected(binding, facts)
                if self.mode == .shortLease && lease == entry.2 { self.advance(to: 50) }
                if self.mode == .pause && lease == entry.2 {
                    self.entered.continuation.yield(())
                    for await _ in self.resume.stream { break }
                }
                return value
            }, close: {
                self.note("close")
                if self.mode == .closeError { throw CocoaError(.fileWriteUnknown) }
            })
        }, observe: { [self] candidate in
            XCTAssertEqual(candidate, target)
            note("observe")
            if mode == .lostRead || mode == .staleProposal { throw CocoaError(.fileReadUnknown) }
            let observed = now()
            if mode == .replaced { replaceSession() }
            if mode == .expire { advance(to: 100) }
            return try .init(sessionID: target.sessionID,
                sessionGeneration: mode == .wrongSession ? .init(rawValue: 3) : target.generation,
                request: request, serviceGenerations: request.requiredServices,
                state: mode == .acknowledgement ? .attachmentAcknowledged(.init(level: .serviceAcknowledged)) :
                    .independentlyVerified(.init(level: .independentlyObserved)),
                observedAt: observed, expiresAt: request.context.deadline.instant)
        }, journal: { [self] command, owner, recovery in
            let pause: Bool
            switch command {
            case .transition(let before, let event, _) where before.state == .running:
                switch event.payload {
                case .effectAcknowledged: pause = mode == .pauseReceipt
                case .effectSubmitted: pause = mode == .pauseCleanup && log.contains("attach")
                default: pause = false
                }
            case .commitOutcome(let event, _):
                pause = mode == .pauseCommit && event.terminalSnapshot?.cancellationRequested == false
            default: pause = false
            }
            if pause {
                entered.continuation.yield(())
                for await _ in resume.stream { break }
            }
            if case .commitOutcome = command {
                if mode == .rollback { await store.armFaultForTesting(.failAfterOutboxWrite) }
                if mode == .lostCommit { await store.armFaultForTesting(.unknownAfterSave) }
            }
            let receipt = try await journal.journal(command, owner: owner, recovery: recovery)
            if case .saveRecoveryProposal = command, mode == .staleProposal { replaceSession() }
            return receipt
        }, events: { value, after in
            try await outbox.events(for: .init(operationID: value.operationID, owner: .developerTools,
                                               scope: value.scope, generations: value.generations, after: after))
        }, clock: self, date: { self.date })
    }

    private func selected(_ binding: IDeviceCommandBinding, _ facts: DeveloperPrerequisites) async throws -> DeviceObservation {
        typealias Adapter = IDeviceDeveloperServices
        let lease = binding.lease
        let native = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
            serviceGeneration: lease.serviceGeneration, session: binding.session)
        let action = lease.capability == .detach ? "detach" : request.protocolKind == .lockdown ? "launch" : "attach"
        let service = Adapter.Service { [self] _, _, _ in
            note(action)
            if mode == .rejected { return .rejected(-8) }
            if mode == .disconnect || (mode == .detachError && action == "detach") { return .disconnected }
            return .acknowledged(imageBytes: nil)
        }
        let result = await NativeHandleOwner.acquire(context: native, executor: try NativeBlockingExecutor(deviceID: lease.target),
            deadline: binding.intent.deadline, clock: self,
            allocator: .init(allocate: { .success(service) }, release: { _ in self.note("release"); return nil }))
        guard case .acquired(let handle) = result else { throw binding.failure(.unavailable) }
        let admission = Adapter.Admission.debug(facts)
        let adapter = Adapter(binding: binding, admission: admission, service: handle, current: { (binding, admission) },
            read: { [self] _ in
                advance()
                let lookup = try IDeviceQuerySelection(request: request.context, lease: selection(.processQuery).2, session: binding.session)
                let proof: Adapter.DebugConfirmation? = log.contains(action) ? .init(
                    process: request.process, effect: binding.intent, command: binding.command, service: self.service,
                    checkedAt: now(), evidence: .init(level: .independentlyObserved)) : nil
                return try .init(selection: lookup, value: process(binding.command.subjectIDs), debug: proof)
            }, clock: self, date: { self.date })
        do {
            let value = try await adapter.perform()
            _ = await handle.close()
            return value
        } catch { _ = await handle.close(); throw error }
    }
}
