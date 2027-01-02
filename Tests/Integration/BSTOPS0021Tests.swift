@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTOPS0021Tests: XCTestCase {
    func testMainAndEveryExtensionUseTheirExactProfileAndSurviveReopen() async throws {
        try await withRenewal { f in
            guard case .committed(let event, let state, let confirmations) = try await f.workflow().execute(f.request) else {
                return XCTFail("Expected durable renewal")
            }
            XCTAssertEqual(event.terminalSnapshot?.state, .succeeded)
            let current = try XCTUnwrap(state.currentRecord)
            XCTAssertEqual(confirmations.count, 3)
            XCTAssertEqual(current.expiresAt, f.material.profiles[0].expiresAt)
            XCTAssertNotEqual(current.expiresAt, f.material.profiles[1].expiresAt)
            XCTAssertEqual(current.lastRefreshAt, RenewalMaterialFixture.wall)
            XCTAssertEqual(current.installedApplicationID, f.before.installedApplicationID)
            XCTAssertEqual(current.revision.rawValue, 2)
            XCTAssertEqual(current.signer, f.before.signer)
            XCTAssertEqual(current.artifactID, f.before.artifactID)
            XCTAssertEqual(current.manifestID, f.before.manifestID)
            XCTAssertEqual(current.version, f.before.version)
            XCTAssertEqual(current.build, f.before.build)
            for target in f.material.targets {
                XCTAssertEqual(current.profileBindings.first { $0.target.path == target.path }?.profileID,
                               f.prepared.profiles.profile(for: target.path)?.profileID)
            }
            XCTAssertEqual(f.events, ["perform", "drain", "perform", "drain", "perform", "drain", "publish"])
            try await f.store.close()
            let reopened = try await f.material.open()
            let owner = try f.owner(reopened)
            let saved = try await owner.record(current.installedApplicationID, scope: current.scope,
                generations: f.material.scope.generations, deadline: f.material.deadline)
            XCTAssertEqual(saved, current)
            try await reopened.close()
        }
    }

    func testReversedDeliveriesDoNotUseTheFirstProfilesExpiration() async throws {
        try await withRenewal { f in
            let reversed = ProfileOnlyRenewal.Prepared(profiles: f.prepared.profiles, deliveries: f.prepared.deliveries.reversed())
            guard case .committed(_, let state, _) = try await f.workflow(prepared: reversed).execute(f.request) else {
                return XCTFail("Expected exact target renewal")
            }
            XCTAssertEqual(state.currentRecord?.expiresAt, f.material.profiles[0].expiresAt)
        }
    }

    func testDisconnectAfterOneProfileRetainsExactOriginalRecoveryWithoutUpdatingDates() async throws {
        try await withRenewal(mode: .lostSecond) { f in
            guard case .recoveryRequired(let recovery) = try await f.workflow().execute(f.request) else {
                return XCTFail("Expected uncertain second profile")
            }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertNotNil(recovery.pending)
            XCTAssertEqual(recovery.primary.code, .backendFailure)
            XCTAssertEqual(recovery.primary.effectCertainty, .unknown)
            XCTAssertEqual(f.events, ["perform", "drain", "perform", "drain", "drain"])
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
            XCTAssertEqual(recovery.journal.operationID, f.request.plan.operationID)
            XCTAssertTrue(recovery.journal.hasUnresolvedEffects)
            let draft = try await f.material.owner(f.store).historicalDraft(f.material.operation,
                revision: f.prepared.profiles.revision, scope: f.material.scope, deadline: f.material.deadline)
            XCTAssertEqual(draft?.profiles, f.prepared.profiles)
            XCTAssertTrue(draft?.hasExactFileBindings == true)
        }
    }

    func testAcknowledgementWithoutIndependentInventoryCannotChangeInstalledState() async throws {
        try await withRenewal(mode: .ackOnly) { f in
            guard case .recoveryRequired(let recovery) = try await f.workflow().execute(f.request) else { return XCTFail() }
            XCTAssertEqual(recovery.primary.code, .unknownOutcome)
            XCTAssertTrue(recovery.confirmed.isEmpty)
            XCTAssertNotNil(recovery.result)
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
            XCTAssertEqual(f.events, ["perform", "drain", "drain", "drain"])
        }
    }

    func testWrongApplicationBindingIsRejectedBeforeDeviceMutation() async throws {
        try await withRenewal { f in
            let value = try f.alteredBinding(application: .init(deviceID: .init(UUID()), effectiveBundleID: f.before.key.effectiveBundleID))
            guard case .recoveryRequired(let recovery) = try await f.workflow(prepared: value).execute(f.request) else { return XCTFail() }
            XCTAssertEqual(recovery.primary.code, .staleGeneration)
            XCTAssertFalse(f.events.contains("perform")); XCTAssertFalse(f.events.contains("publish"))
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
        }
    }

    func testWrongPortalDeviceBindingIsRejectedBeforeDeviceMutation() async throws {
        try await withRenewal { f in
            let value = try f.alteredBinding(device: .init(rawValue: "PRIVATE-WRONG-DEVICE"))
            guard case .recoveryRequired(let recovery) = try await f.workflow(prepared: value).execute(f.request) else { return XCTFail() }
            XCTAssertEqual(recovery.primary.code, .staleGeneration)
            XCTAssertFalse(f.events.contains("perform")); XCTAssertFalse(f.events.contains("publish"))
        }
    }

    func testIncompleteAndDuplicateTargetSetsCannotPartiallyInstall() async throws {
        try await withRenewal { f in
            for deliveries in [Array(f.prepared.deliveries.dropLast()), [f.prepared.deliveries[0], f.prepared.deliveries[0], f.prepared.deliveries[2]]] {
                guard case .recoveryRequired(let recovery) = try await f.workflow(prepared:
                    .init(profiles: f.prepared.profiles, deliveries: deliveries)).execute(f.request) else { return XCTFail() }
                XCTAssertEqual(recovery.primary.code, .staleGeneration)
            }
            XCTAssertFalse(f.events.contains("perform")); XCTAssertFalse(f.events.contains("publish"))
        }
    }

    func testStaleGenerationAfterReadbackPreservesConfirmedFactsAndLastGoodRecord() async throws {
        try await withRenewal(mode: .staleAfter) { f in
            guard case .recoveryRequired(let recovery) = try await f.workflow().execute(f.request) else { return XCTFail() }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertEqual(recovery.primary.code, .staleGeneration)
            XCTAssertEqual(recovery.primary.effectCertainty, .unknown)
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
            XCTAssertEqual(f.events, ["perform", "drain", "drain", "drain"])
        }
    }

    func testDurableOutcomeRollbackAndUnknownReceiptKeepPublicationInputs() async throws {
        for mode in [RenewalFixture.Mode.rollback, .lostCommit] {
            try await withRenewal(mode: mode) { f in
                guard case .recoveryRequired(let recovery) = try await f.workflow().execute(f.request) else { return XCTFail() }
                XCTAssertEqual(recovery.confirmed.count, 3)
                XCTAssertNotNil(recovery.publication)
                XCTAssertNotNil(recovery.installed)
                let saved = try await f.read()
                XCTAssertEqual(saved?.revision.rawValue, mode == .rollback ? 1 : 2)
            }
        }
    }

    func testDrainFailureIsNotRetriedAndDoesNotAdvanceTheNextTarget() async throws {
        try await withRenewal(mode: .drain) { f in
            guard case .recoveryRequired(let recovery) = try await f.workflow().execute(f.request) else { return XCTFail() }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertNotNil(recovery.cleanup)
            XCTAssertEqual(recovery.cleanupPending.count, 3)
            XCTAssertEqual(f.events, ["perform", "drain", "drain", "drain"])
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
        }
    }

    func testCancellationBeforePreparationStartsNoOwnerWork() async throws {
        try await withRenewal { f in
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await f.workflow().execute(f.request)
            }
            guard case .recoveryRequired(let recovery) = try await task.value else { return XCTFail() }
            XCTAssertEqual(recovery.primary.code, .cancelled)
            XCTAssertFalse(f.events.contains("perform")); XCTAssertFalse(f.events.contains("publish"))
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
        }
    }

    func testCancellationAfterDeviceReplyRetainsUncertainContextAndDrainsOnce() async throws {
        try await withRenewal(mode: .cancelReply) { f in
            let task = Task { try await f.workflow().execute(f.request) }
            guard case .recoveryRequired(let recovery) = try await task.value else { return XCTFail() }
            XCTAssertEqual(recovery.primary.code, .cancelled)
            XCTAssertNotNil(recovery.pending)
            XCTAssertNotNil(recovery.result)
            XCTAssertEqual(f.events, ["perform", "drain", "drain", "drain"])
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
        }
    }

    func testFailureClosesEveryAcquiredLeaseExactlyOnce() async throws {
        try await withRenewal(mode: .lostSecond) { f in
            _ = try await f.workflow().execute(f.request)
            XCTAssertEqual(f.events.filter { $0 == "drain" }.count, f.prepared.deliveries.count)
        }
    }

    func testExpiredDeadlineCannotStartPreparationOrDeviceMutation() async throws {
        try await withRenewal { f in
            guard case .recoveryRequired(let recovery) = try await f.workflow(clock: RenewalExpiredClock()).execute(f.request) else {
                return XCTFail("Expired request must remain unexecuted")
            }
            XCTAssertEqual(recovery.primary.code, .deadlineExceeded)
            XCTAssertFalse(f.events.contains("perform")); XCTAssertFalse(f.events.contains("publish"))
            let unchanged = try await f.read(); XCTAssertEqual(unchanged, f.before)
        }
    }

    func testConsumedWorkflowCannotRedispatchAndDiagnosticsAreRedacted() async throws {
        try await withRenewal(mode: .lostSecond) { f in
            let worker = f.workflow()
            let result = try await worker.execute(f.request)
            let before = f.events
            do { _ = try await worker.execute(f.request); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            XCTAssertEqual(f.events, before)
            let rendered = String(describing: result) + String(reflecting: result)
                + String(reflecting: f.request)
            for value in [f.material.installed.effectiveBundleID.rawValue, "PRIVATE-PROFILE-DEVICE",
                          f.material.base.installation.rawValue.uuidString] {
                XCTAssertFalse(rendered.contains(value))
            }
        }
    }
}

func withRenewal(mode: RenewalFixture.Mode = .success, isolation: isolated (any Actor)? = #isolation,
                         _ body: (RenewalFixture) async throws -> Void) async throws {
    let f = try await RenewalFixture(mode: mode)
    do { try await body(f); try await f.store.close(); f.material.cleanup() }
    catch { try? await f.store.close(); f.material.cleanup(); throw error }
}

final class RenewalFixture: @unchecked Sendable {
    enum Mode: Sendable { case success, lostSecond, ackOnly, staleAfter, rollback, lostCommit, drain, cancelReply }
    fileprivate let material: RenewalMaterialFixture
    var storage: ArtifactRepositoryFixture { material.base }
    var schema: StoreSchema { material.schema }
    let store: PrivateStore
    let repository: AppManagementRepository
    let before: InstalledApplicationRecord
    let request: ProfileOnlyRenewal.Request
    let prepared: ProfileOnlyRenewal.Prepared
    let mode: Mode
    private let lock = NSLock()
    private var log: [String] = []
    var events: [String] { lock.withLock { log } }
    func note(_ value: String) { lock.withLock { log.append(value) } }

    init(mode: Mode, alongside first: RenewalFixture? = nil) async throws {
        self.mode = mode
        let f = try RenewalMaterialFixture(sibling: first?.material)
        material = f
        let store: PrivateStore
        if let first { store = first.store } else { store = try await f.open() }
        self.store = store
        let inputs = try await f.request(store, kind: .profileRefresh, sources: .new)
        let commands = try await f.commands(inputs)
        let values = try f.prepared(await f.acquire(store, inputs, commands: commands))
        let fence = ConfigurationGenerationFenceCoordinator(initial: [f.scope.scope: f.scope.generations], clock: f.clock)
        let repo = try AppManagementRepository(store: store, schema: f.schema, installationID: f.base.installation,
            generations: fence, clock: f.clock)
        repository = repo
        let extensions = try f.targets.dropFirst().map {
            try InstalledExtensionRecord(path: $0.path, parentPath: f.targets[0].path,
                originalBundleID: $0.originalBundleID, effectiveBundleID: $0.effectiveBundleID)
        }
        let prior = try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: f.installed,
            revision: .init(rawValue: 1), scope: f.scope.scope, mainBundlePath: f.targets[0].path,
            originalMainBundleID: f.targets[0].originalBundleID, extensions: extensions,
            signer: .init(identityID: f.selection.identityID, signingKey: f.selection.signingKey), profileBindings: [],
            version: "1", build: "1", installedAt: RenewalMaterialFixture.wall.addingTimeInterval(-120),
            expiresAt: RenewalMaterialFixture.wall.addingTimeInterval(30), activity: .active, evidence: .init(level: .independentlyObserved))
        before = prior
        try await Self.seed(prior, f: f, repo: repo)
        let selection = try SelectionContext(scope: f.scope.scope, selectedApplications: [
            .installed(id: prior.installedApplicationID, key: prior.key, revision: prior.revision)],
            configurationRevision: inputs.operation.context.configurationRevision, generations: f.scope.generations,
            interactionPolicy: .foreground, deadline: f.deadline)
        let context = DeviceRequestContext(operation: f.operation, scope: f.scope.scope,
            generations: f.scope.generations, deadline: f.deadline)
        let capabilities = try [DeviceCapability.profileInstall, .profileList].map { kind in
            let key = try Self.capabilityKey(f.digest)
            return try CapabilitySnapshot(target: f.installed.deviceID, capability: kind, key: key,
                status: .qualified(.init(UUID())), generations: f.scope.generations,
                observedAt: .init(uptimeNanoseconds: 1), expiresAt: f.deadline.instant)
        }
        let expected = try InstalledApplicationExpectation(installedApplicationID: prior.installedApplicationID, key: prior.key,
            revision: prior.revision, originalMainBundleID: prior.originalMainBundleID, signer: prior.signer,
            extensionBundleIDs: prior.extensions.map(\.effectiveBundleID))
        let plan = try AppPlan(command: .profileRefresh(trigger: .init(UUID())), selection: selection, operationPlan: inputs.operation,
            attemptID: f.operation.attemptID, expectedInstalledApplications: [expected], capabilitySnapshots: capabilities,
            provisionPlan: inputs.plan, profileSet: values.profiles,
            profileValidation: .evaluate(values.profiles, against: inputs.plan.authorization, at: RenewalMaterialFixture.wall),
            issuedAt: f.clock.now())
        let state = try await Self.start(inputs.operation, f.operation, f: f, repo: repo)
        request = try .init(plan: plan, previous: prior, journal: state)
        let deliveries = try f.targets.map { target in
            let profile = try XCTUnwrap(values.profiles.profile(for: target.path))
            let candidate = try ProfileCandidate(input: .init(referenceID: XCTUnwrap(values.file(for: target.path)).id,
                expectedDigest: profile.profileID, scope: f.scope, operation: f.operation, deadline: f.deadline),
                target: target, profile: profile, at: f.clock.now())
            let binding = try InstalledProfileBinding(scope: f.scope, application: f.installed, device: f.device.identifier,
                target: target, profileID: profile.profileID, profileUUID: profile.profileUUID, identity: f.selection,
                certificateID: f.selection.signingKey.certificateID, revision: .init(rawValue: 1))
            let command = DeviceCommand.installProfile(target: f.installed.deviceID, profile: profile.profileID, expectedPriorState: .absent)
            let lease = try Self.lease(.profileInstall, context, f.digest)
            let effect = EffectIntent(operationID: f.operation.operationID, effectID: .init(UUID()), attemptID: f.operation.attemptID,
                planVersion: inputs.operation.version, kind: .profileMutation, scope: f.scope.scope,
                generations: f.scope.generations, subjectIDs: command.subjectIDs, desiredDigest: command.desiredDigest,
                priorDigest: command.expectedPriorDigest, deadline: f.deadline, requiresObservation: true)
            return ProfileOnlyRenewal.Delivery(candidate: candidate, binding: binding, command: command, lease: lease, effect: effect)
        }
        prepared = .init(profiles: values.profiles, deliveries: deliveries)
    }

    func owner(_ value: PrivateStore) throws -> AppManagementRepository {
        try .init(store: value, schema: material.schema, installationID: material.base.installation,
            generations: ConfigurationGenerationFenceCoordinator(initial: [material.scope.scope: material.scope.generations], clock: material.clock),
            clock: material.clock)
    }
    func read() async throws -> InstalledApplicationRecord? {
        try await repository.record(before.installedApplicationID, scope: before.scope,
            generations: material.scope.generations, deadline: material.deadline)
    }

    func workflow(prepared: ProfileOnlyRenewal.Prepared? = nil, clock: (any MonotonicClock)? = nil) -> ProfileOnlyRenewal {
        let f = material
        return ProfileOnlyRenewal(prepare: { [self] _ in prepared ?? self.prepared },
            current: { [self] _ in
                if mode == .staleAfter && !events.isEmpty {
                    throw Failure(classification: .init(domain: .application, code: .staleGeneration, phase: .observing,
                        retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
                }
            },
            perform: { [self] item, _ in
                note("perform")
                if mode == .lostSecond && events.filter({ $0 == "perform" }).count == 2 { throw CocoaError(.fileReadUnknown) }
                let receipt = EffectReceipt(operationID: item.effect.operationID, effectID: item.effect.effectID,
                    scope: item.effect.scope, generations: item.effect.generations, serviceGeneration: item.lease.serviceGeneration,
                    subjectIDs: item.effect.subjectIDs, recordedAt: RenewalMaterialFixture.wall,
                    certainty: mode == .ackOnly ? .unknown : .confirmed, evidence: .init(level: mode == .ackOnly ? .serviceAcknowledged : .independentlyObserved,
                        expectedDigest: item.effect.desiredDigest, actualDigest: item.effect.desiredDigest))
                if mode == .cancelReply { withUnsafeCurrentTask { $0?.cancel() } }
                return try DeviceObservation(result: .effect(receipt), observedSubjects: item.effect.subjectIDs,
                    backendCode: nil, evidence: mode == .ackOnly ? .serviceCompleted : .readBackVerified)
            }, drain: { [self] _ in
                note("drain")
                if mode == .drain { throw CocoaError(.fileWriteUnknown) }
            }, persist: { [self] command in
                try await repository.persist(command, recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            }, publish: { [self] event, installed in
                note("publish")
                if mode == .rollback { await store.armFaultForTesting(.failAfterOutboxWrite) }
                if mode == .lostCommit { await store.armFaultForTesting(.unknownAfterSave) }
                return try await repository.commitOutcome(event, installedState: installed, holds: [],
                    recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            }, clock: clock ?? f.clock, date: { RenewalMaterialFixture.wall })
    }

    func alteredBinding(application: InstalledApplicationKey? = nil, device: PortalDeviceIdentifier? = nil) throws -> ProfileOnlyRenewal.Prepared {
        var items = prepared.deliveries
        let item = items.removeFirst()
        let old = item.binding
        let binding = try InstalledProfileBinding(scope: old.scope, application: application ?? old.application,
            device: device ?? old.device, target: old.target, profileID: old.profileID, profileUUID: old.profileUUID,
            identity: old.identity, certificateID: old.certificateID, revision: old.revision)
        items.insert(.init(candidate: item.candidate, binding: binding, command: item.command,
            lease: item.lease, effect: item.effect), at: 0)
        return .init(profiles: prepared.profiles, deliveries: items)
    }

    static func capabilityKey(_ hash: ByStoreDomain.SHA256Digest) throws -> CapabilityKey {
        try .init(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
            osBuild: "fixture", deviceFamily: "phone", protocolKind: .lockdown, route: .usb,
            service: .init("com.apple.misagent"), featureVariant: "fixture")
    }

    static func lease(_ kind: DeviceCapability, _ context: DeviceRequestContext, _ hash: ByStoreDomain.SHA256Digest) throws -> DeviceLease {
        let service = DeviceServiceID("com.apple.misagent")
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
            osBuild: "fixture", deviceFamily: "phone", protocolKind: .lockdown, route: .usb, service: service, featureVariant: "fixture")
        let request = try CapabilityRequest(target: XCTUnwrap(context.scope.deviceID), capability: kind, key: key, context: context)
        let capability = try CapabilitySnapshot(target: request.target, capability: kind, key: key, status: .qualified(.init(UUID())),
            generations: context.generations, observedAt: .init(uptimeNanoseconds: 1), expiresAt: context.deadline.instant)
        return try DeviceLease(id: UUID(), request: request, capability: capability,
            serviceGeneration: .init(serviceID: service, generation: .init(rawValue: 4)),
            expiresAt: context.deadline.instant, now: .init(uptimeNanoseconds: 1))
    }

    static func advance(_ payload: OperationEventPayload, state: OperationSnapshot, repo: AppManagementRepository) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: state.operationID, attemptID: state.attemptID,
            expectedRevision: state.revision, payload: payload)
        let next = try OperationReducer().reduce(state, event)
        _ = try await repo.persist(.transition(before: state, event: event, committedSnapshot: next),
            recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
        return next
    }

    fileprivate static func start(_ plan: OperationPlan, _ op: OperationIdentity, f: RenewalMaterialFixture,
                      repo: AppManagementRepository) async throws -> OperationSnapshot {
        let initial = try OperationSnapshot(plan: plan, attemptID: op.attemptID)
        _ = try await repo.persist(.admit(plan: plan, initialSnapshot: initial),
            recovery: .init(operationResources: .resourceFree))
        let queued = try await advance(.transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: f.clock.now()))),
            state: initial, repo: repo)
        return try await advance(.transition(to: .running, evidence: .readiness(.init(dependencies: .satisfied,
            conflictLock: .satisfied, preconditions: .satisfied, currentGenerations: f.scope.generations, at: f.clock.now()))),
            state: queued, repo: repo)
    }

    fileprivate static func seed(_ prior: InstalledApplicationRecord, f: RenewalMaterialFixture, repo: AppManagementRepository) async throws {
        let op = f.base.newOperation()
        let context = try FrozenContext(operationID: op.operationID, scope: f.scope.scope, configurationRevision: .init(rawValue: 0),
            generations: f.scope.generations, deadline: .init(instant: RenewalMaterialFixture.wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .install, context: context, requestID: XCTUnwrap(op.requestID),
            version: .init(revision: 1, digest: f.digest), deadline: f.deadline)
        var state = try await start(plan, op, f: f, repo: repo)
        let effect = EffectIntent(operationID: op.operationID, effectID: .init(UUID()), attemptID: op.attemptID,
            planVersion: plan.version, kind: .deviceInstall, scope: f.scope.scope, generations: f.scope.generations,
            subjectIDs: [.device(prior.key.deviceID), .installedApplication(prior.key)],
            desiredDigest: f.digest, priorDigest: nil, deadline: f.deadline, requiresObservation: true)
        state = try await advance(.effectIntended(effect, at: f.clock.now()), state: state, repo: repo)
        state = try await advance(.effectSubmitted(effectID: effect.effectID, attemptID: op.attemptID, at: f.clock.now()), state: state, repo: repo)
        let observation = Observation(id: .init(UUID()), operationID: op.operationID, effectID: effect.effectID,
            scope: f.scope.scope, generations: f.scope.generations, serviceGeneration: nil,
            subjectIDs: effect.subjectIDs, observedAt: RenewalMaterialFixture.wall,
            evidence: .init(level: .independentlyObserved, expectedDigest: f.digest, actualDigest: f.digest))
        state = try await advance(.effectObserved(observation, attemptID: op.attemptID), state: state, repo: repo)
        let committed = OperationCommitReceipt(operationID: op.operationID, attemptID: op.attemptID, planVersion: plan.version,
            observedEffectIDs: [effect.effectID], outcomeDigest: f.digest, committedAt: RenewalMaterialFixture.wall)
        let event = OperationEvent(operationID: op.operationID, attemptID: op.attemptID, expectedRevision: state.revision,
            payload: .transition(to: .succeeded, evidence: .committed(committed, at: f.clock.now())))
        let envelope = try CommittedOperationEvent(before: state, event: event, committedSnapshot: OperationReducer().reduce(state, event))
        let installed = try AppInstalledStateSnapshot(operationID: op.operationID, scope: f.scope.scope,
            generations: f.scope.generations, key: prior.key, presence: .present, currentRecord: prior, lastKnownGoodRecord: nil,
            observedAt: RenewalMaterialFixture.wall, evidence: .init(level: .independentlyObserved))
        _ = try await repo.commitOutcome(envelope, installedState: installed, holds: [],
            recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
    }
}

private struct RenewalMaterialFixture: Sendable {
    enum Sources { case new, retained, shared }
    enum BadProfile: CaseIterable, Sendable { case device, certificate, expiry, trust }

    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let base: ArtifactRepositoryFixture
    let scope: AccountTeamScope
    let operation: OperationIdentity
    let session: SessionLease
    let reading: SessionLease
    let writing: SessionLease
    let schema: StoreSchema
    let peer: RenewalMaterialPeer
    let targets: [BundleTarget]
    let artifact: ArtifactRef
    let manifest: BundleManifest
    let installed: InstalledApplicationKey
    let profiles: [ProvisioningProfile]
    let replacementProfiles: [ProvisioningProfile]
    let shared: ProvisioningProfile
    let device: PortalDeviceDescriptor
    let selection: IdentitySelection
    let replacement: IdentitySelection
    let digest: ByStoreDomain.SHA256Digest
    let files: ProtectedFileStore
    let appIDs: [PortalAppIDDescriptor]
    let existingProfiles: [PortalProfileDescriptor]
    let certificate: PortalCertificateDescriptor
    let candidates: [ProfileID: ArtifactRef]
    var team: AccountTeamKey { device.key.accountTeam }
    var clock: ArtifactRepositoryClock { base.clock }
    var deadline: MonotonicDeadline { base.deadline }

    init(extensionEntitlement: Bool = false, sibling: RenewalMaterialFixture? = nil) throws {
        let base = try sibling?.base ?? ArtifactRepositoryFixture(teamScoped: true)
        self.base = base
        let teamScope = try XCTUnwrap(base.team)
        let team = AccountTeamKey(accountID: teamScope.accountID, appleTeamID: try XCTUnwrap(teamScope.teamID))
        let baseID = sibling == nil ? "org.example.private.main" : "org.example.private.sibling"
        let mainPath = try BundleRelativePath(rawValue: "Payload/Private.app")
        let empty = try ProvisioningEntitlements(entries: [])
        let main = try BundleTarget(path: mainPath, kind: .application, originalBundleID: .init(baseID),
            effectiveBundleID: .init(baseID), entitlements: empty)
        let extensions = try ["First", "Second"].map { name in
            let entitlements = extensionEntitlement && name == "Second"
                ? try ProvisioningEntitlements(entries: [.init(key: "private-extension-entitlement", value: .boolean(true))])
                : empty
            return try BundleTarget(path: BundleRelativePath(rawValue: mainPath.rawValue + "/PlugIns/" + name + ".appex"),
                kind: .appExtension, parentPath: mainPath, originalBundleID: .init(baseID + "." + name),
                effectiveBundleID: .init(baseID + "." + name), entitlements: entitlements)
        }
        let targets = [main] + extensions
        self.targets = targets
        let installed = InstalledApplicationKey(deviceID: sibling?.installed.deviceID ?? .init(UUID()), effectiveBundleID: main.effectiveBundleID)
        self.installed = installed
        let scope = try AccountTeamScope(scope: .init(installationID: base.installation, accountID: team.accountID,
            teamID: team.appleTeamID, deviceID: installed.deviceID, appID: .installed(installed)),
            generations: .init(account: .init(rawValue: 1), session: .init(rawValue: 1), team: .init(rawValue: 1),
                               device: .init(rawValue: 1), pairing: .init(rawValue: 1)))
        self.scope = scope
        operation = base.newOperation()
        schema = try StoreSchema(id: base.schemaID, version: PrivateStore.configurationWriterSchemaVersion,
                                 minimumReadableVersion: 1)

        let reference = try SessionReference(sessionID: .init(UUID()), accountID: team.accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            providerPolicy: .init(providerID: .init("profile-fixture"), revision: .init(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: base.installation, accountID: team.accountID),
            generations: .init(account: reference.accountGeneration, session: reference.sessionGeneration),
            protectionClass: .accountCredential)
        func lease(_ purpose: ApplePurpose) throws -> SessionLease {
            try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: purpose,
                credentialReference: credentials, deadline: base.deadline, issuedAt: base.clock.now())
        }
        session = try lease(.provisioning)
        reading = try lease(.portalRead)
        writing = try lease(.portalMutation)

        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x7f, count: 32))
        self.digest = digest
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")), byteCount: 34,
                                       storageReferenceID: UUID())
        self.artifact = artifact
        let nodes = try targets.map {
            try ManifestTarget(path: $0.path, kind: $0.kind == .application ? .mainApplication : .appExtension,
                parentPath: $0.parentPath, originalBundleID: $0.originalBundleID,
                executablePath: .init(rawValue: $0.path.rawValue + "/Private"), executableDigest: digest,
                infoPlistDigest: digest, byteCount: 1)
        }
        manifest = try BundleManifest(id: .init(digest: digest), artifactID: artifact.id, revision: 1,
            originalMainBundleID: main.originalBundleID, targets: nodes, platform: .init("ios"), expandedByteCount: 3)
        let device = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "DEVICE-KEY"),
            identifier: .init(rawValue: "PRIVATE-PROFILE-DEVICE"), displayName: .init(rawValue: "Fixture"),
            status: .enabled, version: .unversioned)
        self.device = device
        let keyGenerations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        func signer(_ bytes: UInt8) throws -> IdentitySelection {
            let hash = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: bytes, count: 32))
            let key = SigningIdentityKey(certificateID: .init(digest: hash), keyID: .init(UUID()),
                publicKeyFingerprint: .init(digest: hash), accountTeam: team)
            return try IdentitySelection(identityID: .init(UUID()), signingKey: key, keyOwner: .team(team),
                keyGenerations: keyGenerations, policy: .init(use: .appleService, requiresTrustedIssuer: true,
                    requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        }
        let selection = try signer(0x10)
        self.selection = selection
        let replacement = try signer(0x11)
        self.replacement = replacement
        let certificate = try PortalCertificateDescriptor(key: .init(accountTeam: team, kind: .certificate, resourceID: "CERT-KEY"),
            certificateID: selection.signingKey.certificateID, publicKeyFingerprint: selection.signingKey.publicKeyFingerprint,
            status: .active, version: .unversioned, expiresAt: Self.wall.addingTimeInterval(3_600))
        self.certificate = certificate
        let appIDs = try targets.enumerated().map { index, target in
            try PortalAppIDDescriptor(recordID: .init(UUID()), key: .init(accountTeam: team, kind: .appID, resourceID: "APP-\(index)"),
                bundleIdentifier: .init(rawValue: target.effectiveBundleID.rawValue), displayName: .init(rawValue: "Fixture"),
                capabilities: target.capabilities, appGroupKeys: [], version: .unversioned)
        }
        self.appIDs = appIDs
        let existingProfiles = try appIDs.map { app in
            try PortalProfileDescriptor(key: .init(accountTeam: team, kind: .profile,
                resourceID: "EXISTING-" + app.key.resourceID.rawValue), profileID: .init(digest: digest),
                profileUUID: UUID(), bundleIdentifier: app.bundleIdentifier, certificateIDs: [selection.signingKey.certificateID],
                certificateKeys: [certificate.key], deviceKeys: [device.key], appGroupKeys: [], version: .unversioned,
                expiresAt: Self.wall.addingTimeInterval(-1))
        }
        self.existingProfiles = existingProfiles

        var sources: [ArtifactID: Data] = [:]
        var candidates: [ProfileID: ArtifactRef] = [:]
        var outputs: [ProvisioningProfile] = []
        for index in 0...targets.count * 2 {
            // The test reader supplies synthetic verified metadata. It exercises
            // digest/file binding and does not claim cryptographic CMS qualification.
            let prefix = sibling == nil ? "private-CMS-fixture" : "private-CMS-sibling"
            let bytes = Data("\(prefix)-\(index)".utf8)
            let id = try ProfileID(digest: .init(bytes: Data(SHA256.hash(data: bytes))))
            let artifact = try ArtifactRef(id: .init(digest: .init(digest: id.digest), kind: .init("profile")),
                byteCount: UInt64(bytes.count), storageReferenceID: UUID())
            sources[artifact.id] = bytes
            candidates[id] = artifact
            let target = index == targets.count ? main : targets[index % (targets.count + 1)]
            let pattern: ProfileBundlePattern = index == targets.count
                ? .descendants(of: .init("org.example.private")) : .exact(target.effectiveBundleID)
            outputs.append(try Self.profile(for: target, id: id, bundle: pattern, team: team, device: device.identifier,
                signer: index > targets.count ? replacement : selection))
        }
        profiles = Array(outputs.prefix(targets.count))
        shared = outputs[targets.count]
        replacementProfiles = Array(outputs.suffix(targets.count))
        self.candidates = candidates
        files = ProtectedFileStore(rootURL: base.root.appendingPathComponent("m07-files"), installationID: base.installation,
            sourceAccess: RenewalMaterialSources(bytes: sources), clock: base.clock)
        peer = RenewalMaterialPeer(clock: base.clock, apps: appIDs, device: device, certificate: certificate,
            existing: existingProfiles,
            profiles: Dictionary(uniqueKeysWithValues: zip(targets.map(\.effectiveBundleID), profiles)))
    }

    func cleanup() { base.cleanup() }
    func open(fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        try await base.open(version: schema.version, fault: fault)
    }
    func revision(_ store: PrivateStore) async throws -> StoreRevision {
        try await store.revision(for: scope.scope, generations: scope.generations)
    }
    func owner(_ store: PrivateStore) -> ProvisioningRepository {
        ProvisioningRepository(store: store, schema: schema, files: files, rootID: base.rootID, clock: clock, wallNow: { Self.wall })
    }

    func request(_ store: PrivateStore, policy: M08AppExtensionCustomization = .keepAll, kind: OperationKind = .install,
                 sources: Sources, changedSigner: Bool = false) async throws -> MainAndExtensionProfiles.Request {
        let chosen = changedSigner ? replacement : selection
        let currentOperation: OperationIdentity = changedSigner ? base.newOperation() : operation
        let context = try FrozenContext(operationID: currentOperation.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 0), generations: scope.generations,
            deadline: .init(instant: Self.wall.addingTimeInterval(60)), interactionPolicy: .foreground,
            planDigests: .init(artifact: .init(digest: digest), profile: .init(digest: digest)))
        let plan = try OperationPlan(kind: kind, context: context, requestID: XCTUnwrap(currentOperation.requestID),
            version: .init(revision: 1, digest: digest), deadline: deadline)
        let certificateMetadata = try CertificateMetadata(certificateID: chosen.signingKey.certificateID,
            publicKeyFingerprint: chosen.signingKey.publicKeyFingerprint, subject: nil, issuer: nil, teamClaim: team,
            remoteCertificateID: nil, validity: .init(notBefore: Self.wall.addingTimeInterval(-30),
                notAfter: Self.wall.addingTimeInterval(3_600)), issuerTrust: .trusted,
            revocation: .init(status: .good, evidenceLevel: .independentlyObserved, observedAt: Self.wall))
        let report = try IdentityReport(identityID: chosen.identityID, signingKey: chosen.signingKey, keyOwner: chosen.keyOwner,
            scope: scope.scope, generations: chosen.keyGenerations, revision: .init(rawValue: 1),
            lifecycleStatus: .active, keyAvailability: .available, keyCorrespondence: .verified, certificate: certificateMetadata,
            profileMembership: .init(status: .none, profileIDs: []), observedAt: Self.wall)
        let selected = policy == .removeAll ? Array(targets.prefix(1)) : targets
        let overrides: [ProfileOverrideReference] = sources == .shared
            ? [.init(accountTeam: team, targetPath: targets[0].path, profileID: shared.profileID)] : []
        func snapshot(_ kind: PortalResourceKind, _ rows: [PortalResource]) throws -> PortalSnapshot {
            try .init(scope: scope, kind: kind, revision: .init(rawValue: 1), page: .init(), resources: rows, fetchedAt: Self.wall)
        }
        let request = try ProvisionRequest(scope: scope, expectedDevice: device.identifier, identity: chosen,
            identityReport: report, targetGraph: selected, profileOverrides: overrides,
            portalSnapshots: [snapshot(.appID, appIDs.map(PortalResource.appID)),
                snapshot(.device, [.device(device)]), snapshot(.certificate, [.certificate(certificate)]),
                snapshot(.profile, existingProfiles.map(PortalResource.profile))],
            operation: currentOperation, context: context, deadline: deadline)
        let authorization = BundleAuthorizationPlan(request: request, planRevision: .init(digest: digest))
        let provision = try ProvisionPlan(authorization: authorization, profileSources: selected.enumerated().map { i, target in
            let source: ProfileSource
            switch sources {
            case .new: source = .acquireNew
            case .retained: source = .exactReusableProfile((changedSigner ? replacementProfiles : profiles)[i].profileID)
            case .shared: source = i == 0 ? .exactOverride(shared.profileID) : .acquireNew
            }
            return .init(targetPath: target.path, source: source)
        })
        let input: MainAndExtensionProfiles.Targets
        if kind == .profileRefresh {
            input = .installed(try installedRecord())
        } else {
            let stage = try StageLease(id: UUID(), source: artifact, manifest: manifest, operation: currentOperation,
                context: context, deadline: deadline, stageRevision: 1, issuedAt: clock.now())
            let settingScope = try SettingScope(installationID: base.installation)
            let row = ConfigurationSetting(identity: .init(id: try SettingID("SET-048"), scope: settingScope),
                value: try SettingValue(string: policy.rawValue), businessOwner: .artifacts)
            let configuration = try ConfigSnapshot(id: .init(scope: settingScope.identity, schemaVersion: 1,
                revision: context.configurationRevision), scope: settingScope, settings: [row])
            let global = try await M08Settings.loadGlobalConfiguration(from: RenewalMaterialConfiguration(snapshot: configuration),
                expectedScope: settingScope, expectedRevision: context.configurationRevision)
            let choice = try AppExtensionPolicy(stage: stage, manifest: manifest, configuration: .init(configuration: global),
                                                context: context, at: clock.now())
            let resolved = try choice.resolve(stage: stage, context: context, revision: 1, at: clock.now())
            input = .customized(resolved, stage: stage)
        }
        return try .init(plan: provision, operation: plan, targets: input, expectedRevision: await revision(store), batchID: UUID())
    }

    private func installedRecord() throws -> InstalledApplicationRecord {
        let main = targets[0]
        let signer = InstalledSignerReference(identityID: selection.identityID, signingKey: selection.signingKey)
        let bindings = try targets.map { target in
            try InstalledProfileBinding(scope: scope, application: installed, device: device.identifier,
                target: target, profileID: ProfileID(digest: digest), profileUUID: UUID(), identity: selection,
                certificateID: selection.signingKey.certificateID, revision: .init(rawValue: 1))
        }
        let extensions = try targets.dropFirst().map {
            try InstalledExtensionRecord(path: $0.path, parentPath: main.path, originalBundleID: $0.originalBundleID,
                                         effectiveBundleID: $0.effectiveBundleID, profileID: .init(digest: digest))
        }
        return try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: installed,
            revision: .init(rawValue: 1), scope: scope.scope, mainBundlePath: main.path, originalMainBundleID: main.originalBundleID,
            extensions: extensions, signer: signer, profileBindings: bindings, version: "1", build: "1",
            installedAt: Self.wall.addingTimeInterval(-120), activity: .active, evidence: .init(level: .independentlyObserved))
    }

    func commands(_ request: MainAndExtensionProfiles.Request, renewing: Bool = false,
                  wrongProfile: Bool = false) async throws -> [MainAndExtensionProfiles.Generation] {
        let authority = PortalReadAuthority(lease: writing, configuration: request.operation.context.configurationRevision, program: .free)
        let identity = request.plan.authorization.operation
        var output: [MainAndExtensionProfiles.Generation] = []
        for target in request.plan.authorization.targets {
            let index = try XCTUnwrap(targets.firstIndex(of: target))
            let key = renewing ? existingProfiles[wrongProfile ? 1 : index].key
                : try PortalResourceKey(accountTeam: team, kind: .profile, resourceID: "TARGET-\(index)")
            let spec = try PortalProfileSpecification(appIDKey: appIDs[index].key, certificateKeys: [certificate.key],
                deviceKeys: [device.key], appGroupKeys: [], bundleIdentifier: appIDs[index].bundleIdentifier,
                approvedEntitlements: target.entitlements)
            let effectID = EffectID(UUID())
            func command(_ prior: ByStoreDomain.SHA256Digest) throws -> PortalCommand {
                try PortalCommand(scope: scope, operation: identity, effectID: effectID,
                    mutation: renewing ? .updateProfile(key: key, specification: spec) : .createProfile(key: key, specification: spec),
                    preconditions: [.init(key: key, expectedRevision: nil)],
                    expectedPriorStateDigest: prior, desiredStateDigest: profiles[index].profileID.digest, observedPolicy: .profileGeneration)
            }
            func effect(_ prior: ByStoreDomain.SHA256Digest) -> EffectIntent {
                .init(operationID: identity.operationID, effectID: effectID, attemptID: identity.attemptID,
                    planVersion: request.operation.version, kind: .portalMutation, scope: scope.scope, generations: scope.generations,
                    subjectIDs: [.team(team), key.evidenceSubject], desiredDigest: profiles[index].profileID.digest,
                    priorDigest: prior, deadline: deadline, requiresObservation: true)
            }
            let initial = try command(digest)
            let observation = try await peer.inspect(initial, effect: effect(digest), authority: authority)
            let wire = try SideSignPortalMutations.request(for: initial, effect: effect(digest), authority: authority,
                                                          facts: observation.facts, now: clock.now())
            let prior = try observation.digest(submission: wire, command: initial)
            output.append(.init(target: target.path, command: try command(prior), effect: effect(prior)))
        }
        return output
    }

    func acquire(
        _ store: PrivateStore, _ request: MainAndExtensionProfiles.Request, commands: [MainAndExtensionProfiles.Generation] = [],
        session: SessionLease? = nil, clock: (any MonotonicClock)? = nil, observeDraft: Bool = true,
        transform: @escaping @Sendable (MainAndExtensionProfiles.Material, BundleTarget) throws -> MainAndExtensionProfiles.Material? = { value, _ in value }
    ) async throws -> MainAndExtensionProfiles.Result {
        let writer = owner(store)
        let revision = request.operation.context.configurationRevision
        let writeAuthority = PortalReadAuthority(lease: writing, configuration: revision, program: .free)
        let readAuthority = PortalReadAuthority(lease: reading, configuration: revision, program: .free)
        let settings = try SettingScope(installationID: base.installation)
        let portal = SideSignPortalAdapter(transport: peer, readAuthority: { lease in
            if lease == writing { return writeAuthority }
            if lease == reading { return readAuthority }
            throw PortalTransportFailure.make(.staleGeneration)
        }, clock: self.clock, wallTime: { Self.wall }, recordID: { _ in .init(UUID()) },
            mutationAdmission: ScopedPortalMutationAdmission(store: store, schema: schema, configurationScope: settings,
                exchange: peer, fence: peer, clock: self.clock, wallTime: { Self.wall }))
        let workflow = MainAndExtensionProfiles(portal: portal, clock: clock ?? self.clock, wallTime: { Self.wall },
            requireCurrent: { request, lease in
                guard request.plan.authorization.scope == scope, lease == self.session else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: scope.scope)
                }
            },
            read: { source, target, request, lease in
                let id: ProfileID
                switch source {
                case .retained(let value):
                    guard lease == self.session else { throw PortalTransportFailure.make(.staleGeneration) }
                    id = value
                    if let present = try await writer.historicalProfile(id, scope: scope, deadline: deadline) {
                        guard !present.retired else { return nil }
                        return try transform(.init(profile: present.profile, file: present.file), target)
                    }
                case .issued(let key, let value, let receipt):
                    let index = try XCTUnwrap(targets.firstIndex(of: target))
                    guard ["READBACK-APP-\(index)", "EXISTING-APP-\(index)"].contains(key.resourceID.rawValue),
                          receipt.scope == scope, lease == reading else {
                        throw PortalTransportFailure.make(.integrityFailure)
                    }
                    id = value
                }
                let selected = request.plan.authorization.identity
                let profile: ProvisioningProfile
                if id == shared.profileID {
                    profile = shared
                } else if selected == selection {
                    profile = try XCTUnwrap(profiles.first { $0.profileID == id })
                } else {
                    profile = try XCTUnwrap(replacementProfiles.first { $0.profileID == id })
                }
                let file = try await promote(id, operation: request.plan.authorization.operation)
                return try transform(.init(profile: profile, file: file), target)
            },
            save: { profiles, plan, files, batch, expected in
                try await writer.save(profiles, against: plan, protectedFiles: files, batchID: batch, expected: expected)
            },
            readDraft: { request, revision in
                guard observeDraft else { return nil }
                return try await readDraft(request, revision: revision, in: store)
            })
        return try await workflow.acquire(request, session: session ?? self.session, generation: commands,
            mutationSession: commands.isEmpty ? nil : writing, readSession: commands.isEmpty ? nil : reading)
    }

    private func promote(_ id: ProfileID, operation: OperationIdentity) async throws -> ProtectedFileReference {
        let artifact = try XCTUnwrap(candidates[id])
        let stage = try ProtectedFileStage(id: UUID(), source: .artifact(artifact), operation: operation, scope: scope.scope,
            generations: scope.generations, digest: id.digest, byteCount: artifact.byteCount, deadline: deadline)
        let grant = try FileScope(rootID: base.rootID, owner: .provisioning, operation: operation, scope: scope.scope,
            generations: scope.generations, allowedActions: [.write, .rename], deadline: deadline)
        guard case .staged(let file) = try await files.files(.stage(stage), authorization: grant).outcome,
              case .promoted(let protected) = try await files.files(.promote(file, expectedRevision: file.revision),
                                                                     authorization: grant).outcome else {
            throw CocoaError(.fileWriteUnknown)
        }
        return protected
    }

    func readDraft(_ request: MainAndExtensionProfiles.Request, revision: UInt64, in store: PrivateStore) async throws -> ProfileSet? {
        let record = try await owner(store).historicalDraft(request.plan.authorization.operation, revision: revision,
                                                              scope: scope, deadline: deadline)
        guard let record, record.hasExactFileBindings else { return nil }
        return record.profiles
    }

    func assertUnchanged(_ request: MainAndExtensionProfiles.Request, in store: PrivateStore,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let result = try await revision(store)
        XCTAssertEqual(result, request.expectedRevision, file: file, line: line)
        let draft = try await readDraft(request, revision: result.successor().value, in: store)
        XCTAssertNil(draft, file: file, line: line)
    }

    func prepared(_ result: MainAndExtensionProfiles.Result, file: StaticString = #filePath, line: UInt = #line) throws
    -> MainAndExtensionProfiles.Prepared {
        switch result {
        case .prepared(let prepared): return prepared
        case .recoveryRequired(let recovery):
            XCTFail("Unexpected profile recovery \(recovery.failure.code)", file: file, line: line)
            throw recovery.failure
        }
    }

    func expect(_ code: FailureCode, _ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected typed refusal", file: file, line: line) }
        catch let failure as Failure { XCTAssertEqual(failure.code, code, file: file, line: line) }
        catch { XCTFail("Unexpected error type", file: file, line: line) }
    }

    func profile(for target: BundleTarget, id: ProfileID, rejection: BadProfile? = nil) throws -> ProvisioningProfile {
        try Self.profile(for: target, id: id, bundle: .exact(target.effectiveBundleID), team: team, device: device.identifier,
                         signer: selection, rejection: rejection)
    }

    private static func profile(
        for target: BundleTarget, id: ProfileID, bundle: ProfileBundlePattern, team: AccountTeamKey,
        device: PortalDeviceIdentifier, signer: IdentitySelection, rejection: BadProfile? = nil
    ) throws -> ProvisioningProfile {
        let other = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x14, count: 32))
        let trusted = rejection != .trust
        return try ProvisioningProfile(profileID: id, profileUUID: UUID(), accountTeam: team, bundlePattern: bundle,
            createdAt: wall.addingTimeInterval(-20), expiresAt: wall.addingTimeInterval(rejection == .expiry ? -1 : (target.kind == .application ? 600 : (target.path.rawValue.contains("First") ? 200 : 400))),
            certificateIDs: [rejection == .certificate ? .init(digest: other) : signer.signingKey.certificateID],
            deviceIdentifiers: rejection == .device ? [] : [device], appGroups: target.appGroups,
            capabilities: target.capabilities.filter(\.enabled).map(\.identifier), entitlements: target.entitlements,
            signatureTrust: trusted ? .cryptographicallyVerified : .unverified,
            trustEvidence: trusted ? .init(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: wall) : nil)
    }
}

private struct RenewalMaterialConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { snapshot }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.featureUnsupported) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
}

private struct RenewalMaterialSources: ProtectedFileSourceAccess {
    let bytes: [ArtifactID: Data]
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source, let data = bytes[artifact.id] else { throw CocoaError(.fileReadNoSuchFile) }
        try data.withUnsafeBytes(body)
    }
}

private struct RenewalExpiredClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 20_000_000_000) }
}

private final class RenewalMaterialPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    let clock: ArtifactRepositoryClock
    let facts: SideSignPortalMutationFacts
    let profiles: [EffectiveBundleID: ProvisioningProfile]
    private let lock = NSLock()
    private var sent: [PortalWireRequest] = []
    private var interrupted: (EffectiveBundleID, EffectCertainty)?
    var submissions: [PortalWireRequest] { lock.withLock { sent } }

    init(clock: ArtifactRepositoryClock, apps: [PortalAppIDDescriptor], device: PortalDeviceDescriptor,
         certificate: PortalCertificateDescriptor, existing: [PortalProfileDescriptor],
         profiles: [EffectiveBundleID: ProvisioningProfile]) {
        self.clock = clock
        self.profiles = profiles
        var resources = Dictionary(uniqueKeysWithValues: apps.map { ($0.key, PortalResource.appID($0)) })
        resources[device.key] = .device(device)
        resources[certificate.key] = .certificate(certificate)
        for profile in existing { resources[profile.key] = .profile(profile) }
        facts = .init(resources: resources, appGroupMembership: [])
    }

    func interrupt(_ target: BundleTarget, certainty: EffectCertainty) {
        lock.withLock { interrupted = (target.effectiveBundleID, certainty) }
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        throw PortalTransportFailure.make(.unavailable)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let key = try XCTUnwrap(command.resourceKeys.first)
        let visibility: PortalResourceRevisionObservation.State
        if case .createProfile = command.mutation { visibility = .absent } else { visibility = .present(.unversioned) }
        let now = RenewalMaterialFixture.wall
        return try .init(authority: authority, route: .generateTeamProfile,
            snapshot: .init(scope: command.scope, resources: [.init(key: key, state: visibility)], observedAt: now),
            facts: facts, quota: .init(code: .init(rawValue: "profile-quota"), observedValue: 0, limit: 10,
                                     evidenceLevel: .independentlyObserved, observedAt: now),
            dependentKeys: [], naturalKeyAbsent: true, requestID: .init(UUID()), started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let decision = disclosure.decision
        return .init(requestID: decision.id, operationID: decision.operationID, attemptID: decision.attemptID,
                     generations: decision.generations, choice: .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        .init(requestID: request.id) {
            self.lock.withLock { self.sent.append(request) }
            return PortalMutationResponse {
                .init(requestID: request.id, url: request.url, status: 200, body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        let key: PortalResourceKey
        let spec: PortalProfileSpecification
        switch command.mutation {
        case .createProfile(let target, let payload), .updateProfile(let target, let payload): (key, spec) = (target, payload)
        default: throw PortalTransportFailure.make(.integrityFailure)
        }
        let profile = try XCTUnwrap(profiles[spec.bundleIdentifier.value])
        let state = lock.withLock { interrupted }.flatMap { $0.0 == spec.bundleIdentifier.value ? $0.1 : nil }
        if state == .unknown { throw PortalTransportFailure.make(.transportFailure) }
        let created: PortalResourceKey?
        if case .createProfile = command.mutation {
            created = try PortalResourceKey(accountTeam: key.accountTeam, kind: .profile,
                                             resourceID: "READBACK-" + spec.appIDKey.resourceID.rawValue)
        } else { created = nil }
        return .init(resources: [.init(key: key, state: .present(version: .unversioned, stateDigest: profile.profileID.digest),
                                      createdResource: created)], verifiedProfile: state == .partial ? nil : profile)
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        try await body()
    }
}
