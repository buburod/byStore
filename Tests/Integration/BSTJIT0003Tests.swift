@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTJIT0003Tests: XCTestCase {
    func testLockdownAndRemotePairingKeepDistinctEntryAndExactDetach() async throws {
        for path in [PairingProtocol.lockdown, .remotePairing] {
            let f = try await SelectionFixture(path)
            defer { f.files.cleanup() }
            let owner = f.owner()
            let chosen = try await owner.select()
            let p = f.request.process
            XCTAssertEqual(chosen.entry, path == .lockdown
                ? .launchDebug(application: f.request.application.key, processGeneration: p.deviceGeneration)
                : .attachDebug(application: f.request.application.key, processID: p.processID, processGeneration: p.deviceGeneration))
            XCTAssertEqual(chosen.detach, .detachDebug(application: f.request.application.key,
                processID: p.processID, processGeneration: p.deviceGeneration))
            let result = try await owner.execute()
            XCTAssertEqual(result.snapshot.state, .succeeded)
            XCTAssertEqual(result.observation?.effectCertainty, .confirmed)
            XCTAssertEqual(f.log, ["attempt", "restore"])
            await refusal { _ = try await owner.execute() }
            XCTAssertEqual(f.log, ["attempt", "restore"])
        }
    }

    func testThreeEligibleAttemptsAndRestorationAfterEach() async throws {
        for mode in [SelectionFixture.Mode.retry, .exhausted] {
            let f = try await SelectionFixture(.remotePairing, mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            if mode == .retry { _ = try await owner.execute() }
            else { await refusal(.transportFailure) { _ = try await owner.execute() } }
            XCTAssertEqual(f.log, Array(repeating: ["attempt", "restore"], count: 3).flatMap { $0 })
            let last = await owner.lastAttempt
            XCTAssertEqual(last?.snapshot.state, mode == .retry ? .succeeded : .failed)
        }
    }

    func testAcknowledgementUnknownAndFailedDetachCannotBeRetriedOrGranted() async throws {
        for mode in [SelectionFixture.Mode.ack, .unknown, .cleanup] {
            let f = try await SelectionFixture(.remotePairing, mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            await refusal { _ = try await owner.execute() }
            XCTAssertEqual(f.log, ["attempt", "restore"])
            let last = await owner.lastAttempt
            XCTAssertNotNil(last)
        }
    }

    func testRunningBackgroundProcessIsAcceptedButKilledProcessIsNot() async throws {
        let f = try await SelectionFixture()
        defer { f.files.cleanup() }
        _ = try await f.owner().select()
        let killed = try await SelectionFixture(.remotePairing, .absent)
        defer { killed.files.cleanup() }
        await refusal(.unavailable) { _ = try await killed.owner().execute() }
        XCTAssertTrue(killed.log.isEmpty)
    }

    func testWrongPIDAndGenerationAfterSuspensionCannotReachAttempt() async throws {
        for mode in [SelectionFixture.Mode.stale, .expired, .cancel] {
            let f = try await SelectionFixture(.remotePairing, mode)
            defer { f.files.cleanup() }
            let task = Task { try await f.owner().execute() }
            await refusal(mode == .stale ? .staleGeneration : mode == .expired ? .deadlineExceeded : .cancelled) {
                _ = try await task.value
            }
            XCTAssertTrue(f.log.isEmpty)
        }
    }

    func testRestorationFailurePreservesPrimaryAndStopsRetry() async throws {
        let f = try await SelectionFixture(.remotePairing, .restore)
        defer { f.files.cleanup() }
        let owner = f.owner()
        await refusal(.transportFailure) { _ = try await owner.execute() }
        let cleanup = await owner.restorationFailure
        XCTAssertEqual(cleanup?.code, .backendFailure)
        XCTAssertEqual(f.log, ["attempt", "restore"])
    }

    func testStorageFailureAndThrownCancellationRestoreWithoutAnotherAttempt() async throws {
        for mode in [SelectionFixture.Mode.storage, .throwCancel] {
            let f = try await SelectionFixture(.remotePairing, mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            await refusal(mode == .throwCancel ? .cancelled : .persistenceFailure) { _ = try await owner.execute() }
            XCTAssertEqual(f.log, ["attempt", "restore"])
        }
    }

    func testForeignOperationAndLateProcessReadbackCannotBeAccepted() async throws {
        for mode in [SelectionFixture.Mode.foreign, .late] {
            let f = try await SelectionFixture(.remotePairing, mode)
            defer { f.files.cleanup() }
            let owner = f.owner()
            await refusal(.staleGeneration) { _ = try await owner.execute() }
            XCTAssertEqual(f.log, ["attempt", "restore"])
        }
    }

    func testEmptySuccessCannotClaimIndependentCapability() async throws {
        let f = try await SelectionFixture(.remotePairing, .empty)
        defer { f.files.cleanup() }
        await refusal(.unknownOutcome) { _ = try await f.owner().execute() }
    }

    func testUnlinkedInitialAndRetryOperationsCannotReplaceFrozenRequest() async throws {
        for mode in [SelectionFixture.Mode.unlinked, .unlinkedRetry] {
            let f = try await SelectionFixture(.remotePairing, mode)
            defer { f.files.cleanup() }
            await refusal(.staleGeneration) { _ = try await f.owner().execute() }
        }
    }

    func testMissingDetachCannotClaimIndependentCapability() async throws {
        let f = try await SelectionFixture(.remotePairing, .noDetach)
        defer { f.files.cleanup() }
        await refusal(.unknownOutcome) { _ = try await f.owner().execute() }
    }

    func testFailedCleanupCannotBeMaskedByIndependentReadback() async throws {
        let f = try await SelectionFixture(.remotePairing, .cleanup)
        defer { f.files.cleanup() }
        let owner = f.owner()
        await refusal(.backendFailure) { _ = try await owner.execute() }
        let value = await owner.lastAttempt
        let last = try XCTUnwrap(value)
        XCTAssertFalse(String(describing: last).contains("private.selection"))
        XCTAssertFalse(String(reflecting: last).contains(f.request.process.processStartObservationID.rawValue.uuidString))
    }

    private func refusal(_ expected: FailureCode? = nil, _ body: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do { try await body(); XCTFail("Expected typed refusal", file: file, line: line) }
        catch let issue as Failure {
            if let expected { XCTAssertEqual(issue.code, expected, file: file, line: line) }
            XCTAssertFalse(String(describing: issue).contains("private.selection"))
        } catch { XCTFail("Untyped failure", file: file, line: line) }
    }
}

private final class SelectionFixture: MonotonicClock, @unchecked Sendable {
    enum Mode: Sendable { case valid, retry, exhausted, ack, unknown, cleanup, absent, stale, expired, cancel
        case restore, storage, throwCancel, foreign, late, empty, noDetach, unlinked, unlinkedRetry }
    private let lock = NSLock()
    private var time: UInt64 = 10
    private var events: [String] = []
    private var changed = false
    private var previous: OperationSnapshot?
    var log: [String] { lock.withLock { events } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func note(_ text: String) { lock.withLock { events.append(text) } }
    let files: ArtifactRepositoryFixture
    let store: PrivateStore
    let request: JITRequest
    let mode: Mode
    let hash: SHA256Digest

    init(_ path: PairingProtocol = .lockdown, _ mode: Mode = .valid) async throws {
        self.mode = mode
        files = try ArtifactRepositoryFixture()
        store = try await files.open()
        hash = try .init(bytes: Data(repeating: 3, count: 32))
        let device = DeviceID(UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.private.selection"))
        let application = try InstalledApplicationRevisionBinding(installedApplicationID: .init(UUID()), key: app, revision: .init(rawValue: 1))
        let scope = try Scope(installationID: files.installation, deviceID: device, appID: .installed(app))
        let gens = ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        let context = DeviceRequestContext(operation: files.newOperation(), scope: scope, generations: gens,
                                           deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let process = try JITProcessIdentity(deviceID: device, application: application,
            snapshot: .init(bundleID: app.effectiveBundleID, processID: 31, generation: .init(rawValue: 2),
                            evidence: .init(level: .independentlyObserved)),
            processStartObservationID: .init(UUID()), processGeneration: .init(rawValue: 6))
        let generation = ServiceGenerationReference(serviceID: .init("fixture.debug"), generation: .init(rawValue: 2))
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
            osBuild: "fixture", deviceFamily: "phone", protocolKind: path, route: .usb, service: generation.serviceID, featureVariant: "fixture")
        let cap = try CapabilityRequest(target: device, capability: path == .lockdown ? .debugLaunch : .debugAttach, key: key, context: context)
        request = try .init(context: context, application: application, process: process, protocolKind: path,
            executionPath: .direct, interactionPolicy: .foreground, capabilityRequest: cap, requiredServices: [generation])
    }

    func owner() -> JitProtocolSelection {
        JitProtocolSelection(request: request, clock: self, current: { [self] in
            if lock.withLock({ changed }) { throw failure(.staleGeneration) }
            return request
        }, prerequisites: { [self] input in
            XCTAssertEqual(input, request)
            let facts = try prerequisites()
            if mode == .stale { lock.withLock { changed = true } }
            if mode == .expired { lock.withLock { time = 100 } }
            if mode == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
            return facts
        }, attempt: { [self] _, index in
            note("attempt")
            if mode == .throwCancel { throw CancellationError() }
            if mode == .storage { await store.armFaultForTesting(.saveFailedBeforeCommit) }
            return try await complete(index)
        }, restore: { [self] _ in note("restore"); if mode == .restore { throw CocoaError(.fileWriteUnknown) } })
    }

    private func prerequisites() throws -> DeveloperPrerequisites {
        let expiry = request.context.deadline.instant
        let kinds: [DeveloperPrerequisiteKind] = [.deviceUnlocked, .developerModeEnabled, .applicationRunning,
            .compatibleDeveloperImage, .trustcacheAvailable, .manifestAvailable] + request.requiredServices.map { .requiredService($0.serviceID) }
        let facts = try kinds.map { kind in
            try DeveloperPrerequisiteFact(kind: kind, state: mode == .absent && kind == .applicationRunning ? .notSatisfied : .satisfied,
                observationID: .init(UUID()), evidence: .init(level: .independentlyObserved), generations: request.context.generations,
                process: kind == .applicationRunning ? request.process : nil,
                service: kind == .requiredService(request.requiredServices[0].serviceID) ? request.requiredServices[0] : nil,
                observedAt: now(), expiresAt: expiry)
        }
        let cap = request.capabilityRequest
        return try .init(request: request, capability: .init(target: request.deviceID, capability: cap.capability, key: cap.key,
            status: .qualified(.init(UUID())), generations: request.context.generations, observedAt: now(), expiresAt: expiry), facts: facts)
    }

    private func complete(_ index: Int) async throws -> JitProtocolSelection.Attempt {
        let old = request.context
        let context = DeviceRequestContext(operation: index == 1 && mode != .foreign && mode != .unlinked ? old.operation : files.newOperation(), scope: old.scope, generations: old.generations, deadline: old.deadline)
        let cap = try CapabilityRequest(target: request.deviceID, capability: request.capabilityRequest.capability,
                                        key: request.capabilityRequest.key, context: context)
        let req = try JITRequest(context: context, application: request.application, process: request.process,
            protocolKind: request.protocolKind, executionPath: .direct, interactionPolicy: .foreground,
            capabilityRequest: cap, requiredServices: request.requiredServices)
        let frozen = try FrozenContext(operationID: context.operation.operationID, scope: context.scope, configurationRevision: .init(rawValue: 1),
            generations: context.generations, deadline: .init(instant: Date(timeIntervalSince1970: 1_700_000_000)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .jit, context: frozen, requestID: XCTUnwrap(context.operation.requestID),
                                    version: .init(revision: 1, digest: hash), deadline: old.deadline)
        let prior = lock.withLock { previous }
        var snapshot = try prior != nil && mode != .unlinkedRetry
            ? OperationReducer().makeRetry(of: XCTUnwrap(prior), using: plan, attemptID: context.operation.attemptID)
            : OperationSnapshot(plan: plan, attemptID: context.operation.attemptID)
        let journal = OperationJournalStore(store: store, schema: files.schema)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: snapshot), owner: .developerTools,
                                       recovery: .init(operationResources: .resourceFree))
        func advance(_ payload: OperationEventPayload) async throws {
            let event = OperationEvent(operationID: plan.operationID, attemptID: context.operation.attemptID,
                                       expectedRevision: snapshot.revision, payload: payload)
            let next = try OperationReducer().reduce(snapshot, event)
            let envelope = try CommittedOperationEvent(before: snapshot, event: event, committedSnapshot: next)
            _ = try await journal.journal(next.state.isTerminal ? .commitOutcome(event: envelope, installedState: nil) :
                .transition(before: snapshot, event: event, committedSnapshot: next), owner: .developerTools,
                recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            snapshot = next
        }
        try await advance(.transition(to: .queued, evidence: .planAdmitted(.init(requestID: plan.requestID,
            version: plan.version, disposition: .accepted, at: now()))))
        try await advance(.transition(to: .running, evidence: .readiness(.init(dependencies: .satisfied, conflictLock: .satisfied,
            preconditions: .satisfied, currentGenerations: context.generations, at: now()))))
        let shouldFail = mode == .exhausted || mode == .restore || ([.retry, .unlinkedRetry].contains(mode) && index < 3)
        if shouldFail {
            try await advance(.transition(to: .failed, evidence: .knownFailure(failure(.transportFailure, retry: .newAttempt))))
        } else {
            if mode != .empty {
                for _ in 0..<(mode == .noDetach ? 1 : 2) {
                    let intent = EffectIntent(operationID: plan.operationID, effectID: .init(UUID()), attemptID: context.operation.attemptID,
                        planVersion: plan.version, kind: .other, scope: context.scope, generations: context.generations,
                        subjectIDs: [.device(req.deviceID), .installedApplication(req.application.key)], deadline: old.deadline, requiresObservation: true)
                    try await advance(.effectIntended(intent, at: now()))
                    try await advance(.effectSubmitted(effectID: intent.effectID, attemptID: context.operation.attemptID, at: now()))
                    if mode == .unknown {
                        try await advance(.transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)))
                        return .init(request: req, snapshot: snapshot, observation: nil)
                    }
                    let proof = RedactedEvidence(level: .independentlyObserved)
                    try await advance(.effectAcknowledged(.init(operationID: plan.operationID, effectID: intent.effectID,
                        scope: context.scope, generations: context.generations, serviceGeneration: req.requiredServices[0],
                        subjectIDs: intent.subjectIDs, recordedAt: Date(timeIntervalSince1970: 1_700_000_000),
                        certainty: .confirmed, evidence: proof), attemptID: context.operation.attemptID))
                    try await advance(.effectObserved(.init(id: .init(UUID()), operationID: plan.operationID, effectID: intent.effectID,
                        scope: context.scope, generations: context.generations, serviceGeneration: req.requiredServices[0],
                        subjectIDs: intent.subjectIDs, observedAt: Date(timeIntervalSince1970: 1_700_000_000), evidence: proof),
                        attemptID: context.operation.attemptID))
                }
            }
            try await advance(.transition(to: .succeeded, evidence: .committed(.init(operationID: plan.operationID,
                attemptID: context.operation.attemptID, planVersion: plan.version,
                observedEffectIDs: Set(snapshot.effects.map(\.intent.effectID)), outcomeDigest: hash,
                committedAt: Date(timeIntervalSince1970: 1_700_000_000)), at: now())))
        }
        lock.withLock { previous = snapshot }
        let observation = try JITObservation(sessionID: .init(UUID()), sessionGeneration: .init(rawValue: 1), request: req,
            serviceGenerations: req.requiredServices, state: mode == .ack ? .attachmentAcknowledged(.init(level: .serviceAcknowledged)) :
                .independentlyVerified(.init(level: .independentlyObserved)), observedAt: mode == .late ? .init(uptimeNanoseconds: 99) : now(),
            expiresAt: old.deadline.instant)
        return .init(request: mode == .foreign ? request : req, snapshot: snapshot, observation: observation,
                     cleanupFailure: mode == .cleanup ? failure(.backendFailure) : nil)
    }

    private func failure(_ code: FailureCode, retry: RetryDisposition = .never) -> Failure {
        .init(classification: .init(domain: .device, code: code, phase: .observing, retry: retry,
                                   effectCertainty: .unavailable, recoveryAction: .none))
    }
}
