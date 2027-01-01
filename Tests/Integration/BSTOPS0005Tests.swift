@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0005Tests: XCTestCase {
    func testIPABundleAndRemovalCommitOnlyAfterMatchingReadbackAndDrain() async throws {
        for kind in [DeviceCapability.ipaInstall, .bundleInstall] {
            let f = try await ProxyFixture()
            defer { f.files.cleanup() }
            let install = try await f.attempt(kind)
            let result = try await install.run()
            guard case .committed(let event, let state) = result else { return XCTFail() }
            XCTAssertEqual(event.terminalSnapshot?.state, .succeeded)
            XCTAssertEqual(event.terminalSnapshot?.effects.map(\.status), [.observed, .observed])
            XCTAssertEqual(state.currentRecord?.build, "41")
            let saved = try await f.read()
            XCTAssertEqual(saved, state.currentRecord)
            XCTAssertEqual(f.log, ["submitted", "proxy", "query", "release", "acknowledged",
                                   "readback", "drain", "observed", "publish"])
            let remove = try await f.attempt(.appRemove, prior: saved)
            guard case .committed(_, let removed) = try await remove.run() else { return XCTFail() }
            XCTAssertEqual(removed.lastKnownGoodRecord, saved)
            let tombstone = try await f.read()
            XCTAssertEqual(tombstone?.activity, .tombstone)
            XCTAssertEqual(tombstone?.revision.rawValue, 2)
            try await f.store.close()
        }
    }

    func testLostFinalAcknowledgementPersistsRecoveryAcrossReopenWithoutResubmission() async throws {
        let f = try await ProxyFixture()
        defer { f.files.cleanup() }
        let attempt = try await f.attempt(.ipaInstall, mode: .lost)
        let recovery = try await attempt.recovery()
        XCTAssertEqual(recovery.primary.code, .unknownOutcome)
        XCTAssertEqual(recovery.journal.state, .recoveryRequired)
        XCTAssertEqual(recovery.journal.effects.last?.status, .submitted)
        XCTAssertNil(recovery.recordingFailure)
        try await attempt.reject(.staleGeneration)
        XCTAssertEqual(f.log, ["submitted", "proxy", "release", "drain", "recovery"])
        try await f.store.close()
        let store = try await f.files.open(version: f.schema.version)
        let owner = try AppManagementRepository(store: store, schema: f.schema, installationID: f.files.installation,
                                                generations: f.fence, clock: f.files.clock)
        let recovered = try await owner.recoverySnapshot(attempt.initial.operationID, scope: f.scope,
            generations: f.generations, deadline: f.files.deadline)
        XCTAssertEqual(recovered, recovery.journal)
        try await store.close()
    }

    func testServiceCompletionAloneAndMismatchedLookupAreNotInstalled() async throws {
        for mode in [ProxyFixture.Mode.staleLookup, .wrongBuild] {
            let f = try await ProxyFixture()
            defer { f.files.cleanup() }
            let result = try await f.attempt(.bundleInstall, mode: mode).recovery()
            XCTAssertEqual(result.result?.evidence, .serviceCompleted)
            XCTAssertEqual(result.primary.code, mode == .wrongBuild ? .partialEffect : .unknownOutcome)
            XCTAssertEqual(result.journal.state, .recoveryRequired)
            XCTAssertEqual(result.journal.effects.last?.certainty, mode == .wrongBuild ? .partial : .unknown)
            XCTAssertFalse(f.log.contains("readback"))
            let slot = try await f.read()
            XCTAssertNil(slot)
            try await f.store.close()
        }
    }

    func testDeviceSuccessOutboxFailurePreservesLastGoodAndUnresolvedAttempt() async throws {
        let f = try await ProxyFixture()
        defer { f.files.cleanup() }
        guard case .committed(_, let first) = try await f.attempt(.ipaInstall).run() else { return XCTFail() }
        let result = try await f.attempt(.appRemove, mode: .rollback, prior: first.currentRecord).recovery()
        XCTAssertEqual(result.primary.code, .persistenceFailure)
        XCTAssertEqual(result.journal.state, .recoveryRequired)
        XCTAssertEqual(result.journal.effects.last?.status, .observed)
        XCTAssertNil(result.recordingFailure)
        let prior = try await f.read()
        XCTAssertEqual(prior, first.currentRecord)
        // The recovery event now owns the revision of the rolled back transaction.
        let terminal = try XCTUnwrap(result.publication)
        let durable = try await f.owner.recoverySnapshot(terminal.operationID, scope: f.scope,
            generations: f.generations, deadline: f.files.deadline)
        XCTAssertEqual(durable, result.journal)
        XCTAssertEqual(durable.revision, terminal.committedRevision)
        do {
            _ = try await f.owner.reconcileOutcome(terminal, installedState: XCTUnwrap(result.readback?.installed),
                                                   deadline: f.files.deadline)
            XCTFail("Recovery outbox entry accepted as an installation")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        try await f.store.close()
    }

    func testUnknownCommitUsesReadOnlyReconciliationWithoutSecondSubmission() async throws {
        let f = try await ProxyFixture()
        defer { f.files.cleanup() }
        let a = try await f.attempt(.ipaInstall, mode: .unknownCommit)
        let recovery = try await a.recovery()
        let event = try XCTUnwrap(recovery.publication)
        let installed = try XCTUnwrap(recovery.readback?.installed)
        let revision = try await f.store.recoveryStoreRevision(schema: f.schema)
        let saved = try await f.owner.reconcileOutcome(event, installedState: installed, deadline: f.files.deadline)
        XCTAssertEqual(saved?.outcome, .outcomeCommitted(event, installedState: installed))
        XCTAssertNotNil(recovery.recordingFailure)
        try await a.reject(.staleGeneration)
        let after = try await f.store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(after, revision)
        XCTAssertEqual(f.log.filter { $0 == "proxy" }.count, 1)
        try await f.store.close()
    }

    func testMismatchedProofBuildDateDigestOrServiceCannotPublish() async throws {
        for mode in [ProxyFixture.Mode.staleProof, .badDigest, .badMetadata, .wrongService] {
            let f = try await ProxyFixture()
            defer { f.files.cleanup() }
            let r = try await f.attempt(.ipaInstall, mode: mode).recovery()
            XCTAssertEqual(r.primary.code, .integrityFailure)
            XCTAssertEqual(r.journal.state, .recoveryRequired)
            XCTAssertFalse(f.log.contains("publish"))
            XCTAssertEqual(f.log.filter { $0 == "drain" }.count, 1)
            try await f.store.close()
        }
    }

    func testPredispatchReceiptAndFutureSlotCannotCommit() async throws {
        for mode in [ProxyFixture.Mode.oldReceipt, .futureSlot] {
            let f = try await ProxyFixture()
            defer { f.files.cleanup() }
            let attempt = try await f.attempt(.ipaInstall, mode: mode)
            guard case .recoveryRequired(let recovery) = try await attempt.run() else {
                XCTFail("Out-of-window device evidence reached the installed slot for \(mode)")
                try await f.store.close()
                continue
            }
            XCTAssertEqual(recovery.primary.code, .integrityFailure)
            XCTAssertEqual(recovery.journal.state, .recoveryRequired)
            XCTAssertFalse(f.log.contains("publish"))
            let slot = try await f.read()
            XCTAssertNil(slot)
            try await f.store.close()
        }
    }

    func testStaleGenerationCancellationDeadlineAndMissingStageBeforeDispatch() async throws {
        for mode in [ProxyFixture.Mode.stale, .expired, .cancel, .missingStage] {
            let f = try await ProxyFixture()
            defer { f.files.cleanup() }
            let a = try await f.attempt(.ipaInstall, mode: mode)
            try await a.reject(mode == .stale ? .staleGeneration : mode == .cancel ? .cancelled :
                               mode == .expired ? .deadlineExceeded : .invalidInput)
            XCTAssertTrue(f.log.isEmpty)
            try await f.store.close()
        }
    }

    func testForeignOperationLeaseCannotConsumeAnApprovedAttempt() async throws {
        let f = try await ProxyFixture()
        defer { f.files.cleanup() }
        let a = try await f.attempt(.ipaInstall)
        do {
            _ = try await f.attempt(.ipaInstall)
            XCTFail("Second operation acquired a locked slot")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        let other = DeviceRequestContext(operation: f.files.newOperation(), scope: f.scope,
                                         generations: f.generations, deadline: f.files.deadline)
        try await a.reject(.staleGeneration, lease: ProxyFixture.request(.ipaInstall, other, f.hash).1)
        let foreign = try Scope(installationID: .init(UUID()), accountID: f.scope.accountID, deviceID: f.key.deviceID,
                                appID: .installed(f.key))
        let wrongScope = DeviceRequestContext(operation: a.lease.operation, scope: foreign, generations: f.generations,
                                              deadline: f.files.deadline)
        try await a.reject(.staleGeneration, lease: ProxyFixture.request(.ipaInstall, wrongScope, f.hash).1)
        XCTAssertTrue(f.log.isEmpty)
        guard case .committed = try await a.run() else { return XCTFail() }
        try await f.store.close()
    }

    func testFencesAfterSubmissionAndReadbackDoNotPublishOrRetry() async throws {
        for mode in [ProxyFixture.Mode.beforeProxy, .cancelProof, .expireProof, .staleAfterDrain] {
            let f = try await ProxyFixture()
            defer { f.files.cleanup() }
            let r = try await f.attempt(.bundleInstall, mode: mode).recovery()
            XCTAssertEqual(r.primary.code, mode == .cancelProof ? .cancelled : mode == .expireProof ? .deadlineExceeded : .staleGeneration)
            XCTAssertEqual(r.journal.state, .recoveryRequired)
            XCTAssertFalse(f.log.contains("publish"))
            XCTAssertEqual(f.log.filter { $0 == "proxy" }.count, mode == .beforeProxy ? 0 : 1)
            try await f.store.close()
        }
    }

    func testCleanupFailureRetainsPrimaryAndRedactsPrivateState() async throws {
        for mode in [ProxyFixture.Mode.lostAndDrain, .drain] {
            let f = try await ProxyFixture()
            defer { f.files.cleanup() }
            let r = try await f.attempt(.ipaInstall, mode: mode).recovery()
            XCTAssertEqual(r.primary.code, mode == .drain ? .backendFailure : .unknownOutcome)
            XCTAssertEqual(r.cleanup?.code, mode == .drain ? nil : .backendFailure)
            XCTAssertEqual(r.journal.state, .recoveryRequired)
            XCTAssertEqual(f.log.filter { $0 == "drain" }.count, 1)
            for value: Any in [r, r.primary, r.cleanup as Any, r.readback as Any, InstallationProxyCompletion.Outcome.recoveryRequired(r)] {
                let text = String(describing: value) + String(reflecting: value)
                for secret in ["private.proxy", f.key.deviceID.rawValue.uuidString, f.files.installation.rawValue.uuidString] {
                    XCTAssertFalse(text.contains(secret))
                }
            }
            try await f.store.close()
        }
    }
}

private struct ProxyAttempt {
    let workflow: InstallationProxyCompletion
    let command: DeviceCommand
    let lease: DeviceLease
    let effect: EffectIntent
    let initial: OperationSnapshot

    func run() async throws -> InstallationProxyCompletion.Outcome {
        try await workflow.complete(command: command, lease: lease, effect: effect, journal: initial)
    }

    func recovery() async throws -> InstallationProxyCompletion.Recovery {
        guard case .recoveryRequired(let recovery) = try await run() else {
            XCTFail("Unverified effect committed")
            throw CocoaError(.fileReadCorruptFile)
        }
        return recovery
    }

    func reject(_ code: FailureCode, lease: DeviceLease? = nil) async throws {
        do {
            _ = try await workflow.complete(command: command, lease: lease ?? self.lease, effect: effect, journal: initial)
            XCTFail("Expected rejection")
        } catch let failure as Failure { XCTAssertEqual(failure.code, code) }
    }
}

private final class ProxyFixture: MonotonicClock, @unchecked Sendable {
    enum Mode: Sendable {
        case success, lost, lostAndDrain, drain, staleLookup, wrongBuild, rollback, unknownCommit, staleProof
        case badDigest, badMetadata, wrongService, stale, expired, cancel, missingStage, beforeProxy
        case cancelProof, expireProof, staleAfterDrain, oldReceipt, futureSlot
    }
    private let lock = NSLock()
    private var tick: UInt64 = 10
    private var events: [String] = []
    var log: [String] { lock.withLock { events } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: tick) } }
    func move(_ n: UInt64) { lock.withLock { tick = n } }
    func note(_ s: String) { lock.withLock { events.append(s) } }

    let files: ArtifactRepositoryFixture
    let store: PrivateStore
    let owner: AppManagementRepository
    let schema: StoreSchema
    let fence: ConfigurationGenerationFenceCoordinator
    let key = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init("example.private.proxy"))
    let installedID = InstalledAppID(UUID())
    let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 1),
                                         device: .init(rawValue: 2), pairing: .init(rawValue: 3))
    let scope: Scope
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let metadata: JournalRecoveryMetadata
    let hash: SHA256Digest

    init() async throws {
        files = try ArtifactRepositoryFixture()
        scope = try Scope(installationID: files.installation, accountID: .init(UUID()), deviceID: key.deviceID, appID: .installed(key))
        schema = try StoreSchema(id: files.schemaID, version: PrivateStore.appManagementWriterSchemaVersion, minimumReadableVersion: 1)
        fence = ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: files.clock)
        store = try await files.open(version: schema.version)
        owner = try AppManagementRepository(store: store, schema: schema, installationID: files.installation,
                                             generations: fence, clock: files.clock)
        metadata = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
        hash = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
    }

    func read() async throws -> InstalledApplicationRecord? {
        try await owner.record(installedID, scope: scope, generations: generations, deadline: files.deadline)
    }

    func advance(_ before: OperationSnapshot, _ payload: OperationEventPayload) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                                   expectedRevision: before.revision, payload: payload)
        let next = try OperationReducer().reduce(before, event)
        _ = try await owner.persist(.transition(before: before, event: event, committedSnapshot: next), recovery: metadata)
        return next
    }

    func attempt(_ kind: DeviceCapability, mode: Mode = .success, prior: InstalledApplicationRecord? = nil) async throws -> ProxyAttempt {
        let op = files.newOperation()
        let context = DeviceRequestContext(operation: op, scope: scope, generations: generations, deadline: files.deadline)
        let frozen = try FrozenContext(operationID: op.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: generations, deadline: .init(instant: date), interactionPolicy: .foreground)
        let remove = kind == .appRemove
        let plan = try OperationPlan(kind: remove ? .remove : .install, context: frozen, requestID: XCTUnwrap(op.requestID),
                                    version: .init(revision: 1, digest: hash), deadline: files.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: op.attemptID)
        _ = try await owner.persist(.admit(plan: plan, initialSnapshot: initial),
                                    recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let queued = try await advance(initial, .transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: now()))))
        var state = try await advance(queued, .transition(to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                  currentGenerations: generations, at: now()))))
        let bundle = kind == .bundleInstall
        let artifact = ArtifactID(digest: .init(digest: hash), kind: .init(bundle ? "bundle" : "ipa"))
        let name = try DeviceStagingName(op.operationID.rawValue.uuidString + "-" + op.attemptID.rawValue.uuidString
                                        + (bundle ? ".app" : ".ipa"))
        let transfer = DeviceCommand.transferArtifact(target: key.deviceID, artifact: artifact, remoteStagingName: name, expectedByteCount: 4)
        func intent(_ command: DeviceCommand, _ kind: OperationEffectKind) -> EffectIntent {
            EffectIntent(operationID: op.operationID, effectID: .init(UUID()), attemptID: op.attemptID, planVersion: plan.version,
                kind: kind, scope: scope, generations: generations, subjectIDs: command.subjectIDs,
                desiredDigest: command.desiredDigest, priorDigest: command.expectedPriorDigest, deadline: files.deadline,
                requiresObservation: true)
        }
        if !remove && mode != .missingStage {
            let upload = intent(transfer, .artifactWrite)
            state = try await advance(state, .effectIntended(upload, at: now()))
            state = try await advance(state, .effectSubmitted(effectID: upload.effectID, attemptID: op.attemptID, at: now()))
            let observed = Observation(id: .init(UUID()), operationID: op.operationID, effectID: upload.effectID,
                scope: scope, generations: generations, serviceGeneration: .init(serviceID: .init("com.apple.afc"), generation: .init(rawValue: 3)),
                subjectIDs: transfer.subjectIDs, observedAt: date,
                evidence: .init(level: .independentlyObserved, expectedDigest: hash, actualDigest: hash))
            state = try await advance(state, .effectObserved(observed, attemptID: op.attemptID))
        }
        let target = try DeviceVersionTarget(version: "2.0", build: "41")
        let command: DeviceCommand = remove ? .removeApplication(application: key, expectedPriorState: .present(revision: 1, digest: hash))
            : bundle ? .installBundle(application: key, artifact: artifact, expectedPriorState: .absent,
                                      remoteStagingName: name, expectedByteCount: 4, desiredVersion: target)
            : .installIPA(application: key, artifact: artifact, expectedPriorState: .absent,
                          remoteStagingName: name, expectedByteCount: 4, desiredVersion: target)
        let effect = intent(command, remove ? .deviceRemove : .deviceInstall)
        let ready = try await advance(state, .effectIntended(effect, at: now()))
        let (request, lease) = try Self.request(kind, context, hash)
        let session = NativeSessionBinding(scope: scope, id: UUID(), configuration: .init(
            scope: try .init(installationID: files.installation, deviceID: key.deviceID), schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .usb, endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: hash)
        let workflow = InstallationProxyCompletion(current: { [self] snapshot, candidate, active in
            guard candidate == command, active == lease, mode != .stale,
                  !(mode == .beforeProxy && snapshot != ready), !(mode == .staleAfterDrain && log.contains("drain")),
                  try await current(op) == snapshot else { throw Failure.staleProxyFixture }
            if mode == .expired { move(10_000_000_000) }
            if mode == .cancel { throw CancellationError() }
        }, perform: { [self] selected, active, intent in
            let snapshot = try await current(op)
            let binding = try IDeviceCommandBinding(request: request, lease: active, session: session, command: selected,
                                                     submitted: XCTUnwrap(snapshot.effects.last))
            XCTAssertEqual(binding.intent, intent)
            let stage: IDeviceCommands.Stage? = remove ? nil : .init(transfer: transfer, effect: snapshot.effects[0], session: session)
            return try await perform(binding, context, stage, mode)
        }, observe: { [self] _, receipt in
            note("readback")
            if mode == .cancelProof { throw CancellationError() }
            if mode == .expireProof { move(10_000_000_000) }
            let proof = Observation(id: .init(UUID()), operationID: op.operationID, effectID: receipt.effectID, scope: scope,
                generations: generations, serviceGeneration: mode == .wrongService ? nil : lease.serviceGeneration,
                subjectIDs: command.subjectIDs, observedAt: mode == .staleProof ? date.addingTimeInterval(-1) : date,
                evidence: .init(level: .independentlyObserved, expectedDigest: command.desiredDigest,
                                actualDigest: mode == .badDigest ? nil : command.desiredDigest))
            let record: InstalledApplicationRecord? = try remove ? nil : InstalledApplicationRecord(
                installedApplicationID: installedID, key: key, revision: .init(rawValue: 1), scope: scope,
                mainBundlePath: .init(rawValue: "Payload/Private.app"), originalMainBundleID: .init("example.private.proxy"),
                extensions: [], profileBindings: [], version: "2.0", build: mode == .badMetadata ? "42" : "41",
                installedAt: date, activity: .active, evidence: .init(level: .independentlyObserved))
            let slot = try AppInstalledStateSnapshot(operationID: op.operationID, scope: scope, generations: generations,
                key: key, presence: remove ? .absent : .present, currentRecord: record, lastKnownGoodRecord: prior,
                observedAt: mode == .futureSlot ? date.addingTimeInterval(1) : date,
                evidence: .init(level: .independentlyObserved))
            return .init(observation: proof, installed: slot, outcomeDigest: hash)
        }, persist: { [self] command in
            if case .transition(_, let event, _) = command {
                switch event.payload {
                case .effectSubmitted: note("submitted")
                case .effectAcknowledged: note("acknowledged")
                case .effectObserved: note("observed")
                default: note("recovery")
                }
            }
            return try await owner.persist(command, recovery: metadata)
        }, publish: { [self] event, installed in
            note("publish")
            if mode == .rollback { await store.armFaultForTesting(.failAfterOutboxWrite) }
            if mode == .unknownCommit { await store.armFaultForTesting(.unknownAfterSave) }
            return try await owner.commitOutcome(event, installedState: installed, holds: [], recovery: metadata)
        }, drain: { [self] _ in
            note("drain")
            if mode == .lostAndDrain || mode == .drain { throw CocoaError(.fileWriteUnknown) }
        }, clock: self, date: { [date] in date })
        return ProxyAttempt(workflow: workflow, command: command, lease: lease, effect: effect, initial: ready)
    }

    func current(_ op: OperationIdentity) async throws -> OperationSnapshot {
        try await owner.recoverySnapshot(op.operationID, scope: scope, generations: generations, deadline: files.deadline)
    }

    func perform(_ binding: IDeviceCommandBinding, _ request: DeviceRequestContext, _ stage: IDeviceCommands.Stage?,
                 _ mode: Mode) async throws -> DeviceObservation {
        let context = try NativeOwnerContext(deviceID: key.deviceID, generations: generations,
            serviceGeneration: binding.lease.serviceGeneration, session: binding.session)
        let proxy = IDeviceCommands.Proxy { [self] command, _ in
            XCTAssertEqual(binding.command, command)
            note("proxy")
            return mode == .lost || mode == .lostAndDrain ? .lost : .complete
        }
        let acquired = await NativeHandleOwner.acquire(context: context, executor: try NativeBlockingExecutor(deviceID: key.deviceID),
            deadline: files.deadline, clock: self, allocator: .init(allocate: { .success(proxy) },
                release: { _ in self.note("release"); return nil }))
        guard case .acquired(let handle) = acquired else { throw binding.failure(.unavailable) }
        let service = IDeviceCommands(binding: binding, current: { [self] in
            guard try await current(request.operation).effects.last == binding.submitted else { throw binding.failure(.staleGeneration) }
            return binding
        }, clock: self, date: { [date] in mode == .oldReceipt ? date.addingTimeInterval(-1) : date })
        do {
            let response = try await service.perform(proxy: handle, stage: stage) { [self] _ in
                note("query")
                if mode != .staleLookup { move(now().uptimeNanoseconds + 1) }
                let lookup = try IDeviceQuerySelection(request: request,
                    lease: Self.request(.installedAppQuery, request, hash).1, session: binding.session)
                let evidence = RedactedEvidence(level: .independentlyObserved)
                let apps: [InstalledApplicationSnapshot] = try stage == nil ? [] : [
                    .init(key: key, version: "2.0", build: mode == .wrongBuild ? "42" : "41", evidence: evidence)]
                let subjects: [EvidenceSubjectID] = [.device(key.deviceID)] + apps.map { .installedApplication($0.key) }
                let value = try DeviceQueryObservation(id: .init(UUID()), operation: request.operation,
                    scope: scope, generations: generations, observedAt: now(), subjectIDs: subjects,
                    value: .installedApplications(apps), evidence: evidence)
                return try (lookup, DeviceObservation(result: .query(value), observedSubjects: subjects,
                                                      backendCode: nil, evidence: .readBackVerified))
            }
            _ = await handle.close()
            return response
        } catch { _ = await handle.close(); throw error }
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
}

private extension Failure {
    static var staleProxyFixture: Failure {
        Failure(classification: .init(domain: .application, code: .staleGeneration, phase: .validating,
                                      retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}
