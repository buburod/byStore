@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0016Tests: XCTestCase {
    func testConfirmedDeviceRemovalAndLocalReceiptsStayDistinct() async throws {
        try await withRemoval { f, attempt, intent, config in
            let workflow = make(f, attempt, config)
            guard case .removed(let event, let state, let cleanup) = try await workflow.execute(intent) else {
                return XCTFail("No confirmed removal")
            }
            XCTAssertEqual(event.terminalSnapshot?.state, .succeeded)
            XCTAssertEqual(state.presence, .absent)
            XCTAssertEqual(cleanup.count, 2)
            for item in cleanup {
                guard case .confirmed(let receipt) = item else { return XCTFail("No cleanup receipt") }
                XCTAssertEqual(receipt.operation, intent.plan.identity)
            }
            XCTAssertEqual(f.log.suffix(2), ["backup", "customizations"])
            let record = try await f.read()
            XCTAssertEqual(record?.activity, .tombstone)
            await refused(.unavailable) { _ = try await workflow.execute(intent) }
            XCTAssertEqual(f.log.filter { $0 == "proxy" }.count, 2) // initial fixture install and removal
        }
    }

    func testSettingDefaultsToCleanupAndFalseRetainsCustomizations() async throws {
        for setting in [Optional<Bool>.none, false] {
            try await withRemoval(setting: setting) { f, attempt, intent, config in
                guard case .removed(_, _, let cleanup) = try await make(f, attempt, config).execute(intent) else {
                    return XCTFail("Missing removal")
                }
                XCTAssertEqual(cleanup.count, 2)
                if setting == false {
                    guard case .notRequested(.customizations) = cleanup.last else { return XCTFail("Preference ignored") }
                    XCTAssertFalse(f.log.contains("customizations"))
                } else { XCTAssertTrue(f.log.contains("customizations")) }
            }
        }
    }

    func testUnknownDeviceOutcomeRetainsRecordAndStartsNoLocalDeletion() async throws {
        try await withRemoval(mode: .lost) { f, attempt, intent, config in
            let before = try await f.read()
            guard case .deviceUncertain(let recovery) = try await make(f, attempt, config).execute(intent) else {
                return XCTFail("Lost reply reported as removed")
            }
            XCTAssertEqual(recovery.journal.state, .recoveryRequired)
            XCTAssertEqual(recovery.journal.operationID, intent.plan.operationID)
            XCTAssertFalse(f.log.contains("backup"))
            XCTAssertFalse(f.log.contains("customizations"))
            let after = try await f.read()
            XCTAssertEqual(before, after)
        }
    }

    func testSuccessfulUninstallDoesNotMaskLocalBackupFailure() async throws {
        try await withRemoval { f, attempt, intent, config in
            let workflow = make(f, attempt, config, cleanupFailure: .backup)
            guard case .removed(let event, let state, let results) = try await workflow.execute(intent) else {
                return XCTFail("Committed device receipt lost")
            }
            XCTAssertEqual(event.terminalSnapshot?.state, .succeeded)
            XCTAssertEqual(state.presence, .absent)
            guard case .unresolved(.backup, let failure, _) = results.first else { return XCTFail("No separate local failure") }
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertFalse(f.log.contains("customizations"))
            guard case .deferred(.customizations) = results.last else { return XCTFail("Deferred cleanup was hidden") }
            XCTAssertNotNil(state.lastKnownGoodRecord)
        }
    }

    func testStorageRollbackAndLostCommitKeepOriginalRecoveryInputsWithoutCleanup() async throws {
        for mode in [RemovalDeviceFixture.Mode.rollback, .unknownCommit] {
            try await withRemoval(mode: mode) { f, attempt, intent, config in
                guard case .deviceUncertain(let recovery) = try await make(f, attempt, config).execute(intent) else {
                    return XCTFail("Uncertain publication was reported as complete")
                }
                XCTAssertEqual(recovery.journal.operationID, intent.plan.operationID)
                XCTAssertEqual(recovery.publication?.operationID, intent.plan.operationID)
                XCTAssertNotNil(recovery.readback)
                XCTAssertFalse(f.log.contains("backup"))
                XCTAssertFalse(f.log.contains("customizations"))
            }
        }
    }

    func testCustomizationFailureRetainsSuccessfulBackupReceipt() async throws {
        try await withRemoval { f, attempt, intent, config in
            guard case .removed(_, _, let results) = try await make(f, attempt, config, cleanupFailure: .customizations).execute(intent)
            else { return XCTFail("Device outcome erased") }
            guard case .confirmed = results.first, case .unresolved(.customizations, _, _) = results.last else {
                return XCTFail("Separate cleanup outcomes required")
            }
        }
    }

    func testMalformedSnapshotAndWrongRevisionCannotStartUninstall() async throws {
        for malformed in [true, false] {
            try await withRemoval { f, attempt, intent, config in
                let before = f.log.filter { $0 == "proxy" }.count
                await config.replace(try removalConfig(f, revision: malformed ? 1 : 2, malformed: malformed))
                await refused(malformed ? .invalidInput : .staleGeneration) { _ = try await make(f, attempt, config).execute(intent) }
                XCTAssertEqual(f.log.filter { $0 == "proxy" }.count, before)
            }
        }
    }

    func testWrongOwnerReceiptAndAcknowledgementCannotConfirmCleanup() async throws {
        for bad in [1, 2, 3] {
            try await withRemoval { f, attempt, intent, config in
                guard case .removed(_, _, let results) = try await make(f, attempt, config, badReceipt: bad).execute(intent)
                else { return XCTFail("Missing committed removal") }
                guard case .unresolved(.backup, let failure, let receipt) = results.first else {
                    return XCTFail("Foreign cleanup accepted")
                }
                XCTAssertEqual(failure.code, .staleGeneration)
                XCTAssertNotNil(receipt)
                XCTAssertFalse(f.log.contains("customizations"))
            }
        }
    }

    func testCancellationBeforeReadDoesNotSubmit() async throws {
        try await withRemoval { f, attempt, intent, config in
            let before = f.log
            let workflow = make(f, attempt, config)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await workflow.execute(intent)
            }
            await refused(.cancelled) { _ = try await task.value }
            XCTAssertEqual(f.log, before)
        }
    }

    func testDeviceCommitWinningCancellationRetainsReceiptAndStartsNoCleanup() async throws {
        try await withRemoval(mode: .cancelAfterCommit) { f, attempt, intent, config in
            let workflow = make(f, attempt, config)
            let task = Task { try await workflow.execute(intent) }
            guard case .removed(let event, _, let results) = try await task.value else {
                return XCTFail("Committed removal disappeared")
            }
            XCTAssertEqual(event.terminalSnapshot?.state, .succeeded)
            guard case .unresolved(.backup, let failure, nil) = results.first else { return XCTFail("Cancellation not retained") }
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertFalse(f.log.contains("backup"))
        }
    }

    func testLocalCommitWinningCancellationPreservesConfirmedReceipt() async throws {
        try await withRemoval { f, attempt, intent, config in
            let workflow = make(f, attempt, config, cancelAfterCleanup: true)
            let task = Task { try await workflow.execute(intent) }
            guard case .removed(_, _, let results) = try await task.value else { return XCTFail("Removal lost") }
            guard case .confirmed(let receipt) = results.first else { return XCTFail("Durable local receipt downgraded") }
            XCTAssertEqual(receipt.kind, .backup)
            XCTAssertFalse(f.log.contains("customizations"))
        }
    }

    func testStaleOwnerAndUntypedReaderFailureStayBeforeDeviceMutation() async throws {
        try await withRemoval { f, attempt, intent, config in
            let before = f.log.filter { $0 == "proxy" }.count
            let subject = DeleteAppFromDevice(configuration: config, device: attempt.workflow,
                current: { _ in throw CocoaError(.fileReadNoPermission) }, cleanup: { _, _, _ in
                    XCTFail("Unadmitted cleanup")
                    throw CocoaError(.fileWriteUnknown)
                }, clock: f)
            await refused(.backendFailure) { _ = try await subject.execute(intent) }
            XCTAssertEqual(f.log.filter { $0 == "proxy" }.count, before)
        }
    }

    func testChangedSettingAfterDeviceCommitCannotAlterFrozenChoice() async throws {
        try await withRemoval(setting: false) { f, attempt, intent, config in
            let base = make(f, attempt, config, changeConfigAfterDevice: true)
            guard case .removed(_, _, let results) = try await base.execute(intent) else { return XCTFail("No removal") }
            let newer = try await config.snapshot(SettingScope(installationID: f.files.installation))
            XCTAssertEqual(newer.revision.rawValue, 2)
            guard case .notRequested(.customizations) = results.last else { return XCTFail("Frozen setting changed") }
            XCTAssertFalse(f.log.contains("customizations"))
        }
    }

    func testInvalidDeviceIntentAndDiagnosticRenderingArePrivate() async throws {
        try await withRemoval { f, attempt, intent, _ in
            XCTAssertThrowsError(try DeviceUninstallIntent(plan: intent.plan,
                command: .removeApplication(application: .init(deviceID: .init(UUID()), effectiveBundleID: f.key.effectiveBundleID),
                    expectedPriorState: .present(revision: 1, digest: f.hash)),
                lease: attempt.lease, effect: attempt.effect, journal: attempt.initial))
            for text in [String(describing: intent), String(reflecting: intent)] {
                XCTAssertFalse(text.contains("example.private.proxy"))
                XCTAssertFalse(text.contains(intent.plan.operationID.rawValue.uuidString))
            }
        }
    }

    private func refused(_ code: FailureCode, _ run: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do { try await run(); XCTFail("Expected typed failure", file: file, line: line) }
        catch let failure as Failure { XCTAssertEqual(failure.code, code, file: file, line: line) }
        catch { XCTFail("Untyped failure", file: file, line: line) }
    }

    private func make(_ f: RemovalDeviceFixture, _ attempt: RemovalAttempt, _ config: RemovalConfig,
                      cleanupFailure: DeleteAppFromDevice.Cleanup? = nil, badReceipt: Int = 0,
                      cancelAfterCleanup: Bool = false, changeConfigAfterDevice: Bool = false) -> DeleteAppFromDevice {
        DeleteAppFromDevice(configuration: config, device: attempt.workflow, current: { intent in
            XCTAssertEqual(intent.plan.selection.scope, f.scope)
            XCTAssertEqual(intent.plan.selection.generations, f.generations)
            if changeConfigAfterDevice && f.log.filter({ $0 == "publish" }).count == 2 {
                await config.replace(try removalConfig(f, setting: true, revision: 2))
            }
        }, cleanup: { kind, intent, _ in
            f.note(kind.rawValue)
            if cleanupFailure == kind { throw CocoaError(.fileWriteUnknown) }
            let revision = try await f.files.revision(f.store)
            let expected = intent.plan.expectedInstalledApplications[0]
            let identity = intent.plan.identity
            let operation = OperationIdentity(operationID: identity.operationID, attemptID: identity.attemptID,
                parentOperationID: badReceipt == 3 ? .init(UUID()) : identity.parentOperationID, requestID: identity.requestID)
            let receipt = DeleteAppFromDevice.CleanupReceipt(kind: kind, operation: operation,
                application: .init(installedApplicationID: badReceipt == 1 ? .init(UUID()) : expected.installedApplicationID,
                    key: expected.key, revision: expected.revision),
                scope: f.scope, generations: f.generations, configurationRevision: intent.plan.selection.configurationRevision,
                storeRevision: revision, evidence: .init(level: badReceipt == 2 ? .serviceAcknowledged : .independentlyObserved))
            if cancelAfterCleanup { withUnsafeCurrentTask { $0?.cancel() } }
            return receipt
        }, clock: f)
    }
}

private func withRemoval(mode: RemovalDeviceFixture.Mode = .success, setting: Bool? = nil,
    _ body: (RemovalDeviceFixture, RemovalAttempt, DeviceUninstallIntent, RemovalConfig) async throws -> Void) async throws {
    let f = try await RemovalDeviceFixture()
    do {
        let installed = try await f.attempt(.ipaInstall)
        guard case .committed = try await installed.run(), let prior = try await f.read() else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let attempt = try await f.attempt(.appRemove, mode: mode, prior: prior)
        let selection = try SelectionContext(scope: f.scope,
            selectedApplications: [.installed(id: f.installedID, key: f.key, revision: prior.revision)],
            configurationRevision: .init(rawValue: 1), generations: f.generations,
            interactionPolicy: .foreground, deadline: f.files.deadline)
        let context = DeviceRequestContext(operation: attempt.lease.operation, scope: f.scope, generations: f.generations, deadline: f.files.deadline)
        let caps = try [DeviceCapability.appRemove, .installedAppQuery].map { kind in
            let requested = try RemovalDeviceFixture.request(kind, context, f.hash).0
            return try CapabilitySnapshot(target: f.key.deviceID, capability: kind, key: requested.key,
                status: .qualified(.init(UUID())), generations: f.generations, observedAt: .init(uptimeNanoseconds: 1), expiresAt: f.files.deadline.instant)
        }
        let expected = try InstalledApplicationExpectation(installedApplicationID: f.installedID, key: f.key,
            revision: prior.revision, originalMainBundleID: prior.originalMainBundleID, signer: prior.signer, extensionBundleIDs: [])
        let plan = try AppPlan(command: .remove, selection: selection, operationPlan: attempt.initial.plan,
            attemptID: attempt.initial.attemptID, expectedInstalledApplications: [expected], capabilitySnapshots: caps, issuedAt: f.now())
        let intent = try DeviceUninstallIntent(plan: plan, command: attempt.command, lease: attempt.lease,
                                              effect: attempt.effect, journal: attempt.initial)
        let config = try RemovalConfig(value: removalConfig(f, setting: setting))
        try await body(f, attempt, intent, config)
        try await f.store.close()
        f.files.cleanup()
    } catch { try? await f.store.close(); f.files.cleanup(); throw error }
}

private func removalConfig(_ f: RemovalDeviceFixture, setting: Bool? = nil,
                           revision: UInt64 = 1, malformed: Bool = false) throws -> ConfigSnapshot {
    let scope = try SettingScope(installationID: f.files.installation)
    let values = try setting != nil || malformed ? [ConfigurationSetting(identity: .init(id: .init("SET-030"), scope: scope),
        value: malformed ? SettingValue(string: "private malformed setting") : SettingValue(boolean: setting == true),
        businessOwner: .operations)] : []
    return try .init(id: .init(scope: scope.identity, schemaVersion: 1, revision: .init(rawValue: revision)), scope: scope, settings: values)
}

private actor RemovalConfig: ConfigurationPort {
    var value: ConfigSnapshot
    let schema = try! M11Settings.configurationSchema()
    init(value: ConfigSnapshot) { self.value = value }
    func replace(_ value: ConfigSnapshot) { self.value = value }
    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard scope == value.scope, schema.validateSnapshot(value).isEmpty else { throw removalConfigFailure }
        return value
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw removalConfigFailure }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw removalConfigFailure }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw removalConfigFailure }
}
private var removalConfigFailure: Failure {
    .init(classification: .init(domain: .configuration, code: .invalidInput, phase: .validating,
                               retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
}
private struct RemovalAttempt {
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

private final class RemovalDeviceFixture: MonotonicClock, @unchecked Sendable {
    enum Mode: Sendable {
        case success, lost, lostAndDrain, drain, staleLookup, wrongBuild, rollback, unknownCommit, staleProof
        case badDigest, badMetadata, wrongService, stale, expired, cancel, missingStage, beforeProxy
        case cancelProof, expireProof, staleAfterDrain, oldReceipt, futureSlot, cancelAfterCommit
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

    func attempt(_ kind: DeviceCapability, mode: Mode = .success, prior: InstalledApplicationRecord? = nil) async throws -> RemovalAttempt {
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
                  try await current(op) == snapshot else { throw Failure.staleRemovalDeviceFixture }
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
            let result = try await owner.commitOutcome(event, installedState: installed, holds: [], recovery: metadata)
            if mode == .cancelAfterCommit { withUnsafeCurrentTask { $0?.cancel() } }
            return result
        }, drain: { [self] _ in
            note("drain")
            if mode == .lostAndDrain || mode == .drain { throw CocoaError(.fileWriteUnknown) }
        }, clock: self, date: { [date] in date })
        return RemovalAttempt(workflow: workflow, command: command, lease: lease, effect: effect, initial: ready)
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
    static var staleRemovalDeviceFixture: Failure {
        Failure(classification: .init(domain: .application, code: .staleGeneration, phase: .validating,
                                      retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}
