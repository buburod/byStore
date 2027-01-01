@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0020Tests: XCTestCase {
    func testRealManualRefreshPublishesTheExactInstalledSlotAndProfileSubset() async throws {
        try await withManualRefresh { f in
            let input = try batch([f.request], selfID: f.before.installedApplicationID)
            let worker = RefreshAllAndPartialResults(current: { _ in f.request.plan.selection },
                execute: { request in try await f.workflow().execute(request) }, clock: f.runtime)
            let result = try await worker.refresh(input)
            XCTAssertTrue(result.isConfirmedSuccess)
            guard case .completed(.renewed(_, let state, let proofs)) = result.items.first?.outcome else { return XCTFail() }
            XCTAssertEqual(proofs.count, 3)
            let record = try await f.read()
            XCTAssertEqual(record, state.currentRecord)
            XCTAssertEqual(result.items.first?.operation, f.request.plan.identity)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.material.schema) else { return XCTFail() }
            let reopened = try await f.read()
            XCTAssertEqual(reopened, record)
        }
    }

    func testOneExtensionFailureRetainsItsFactsWhileAnotherAppSucceeds() async throws {
        try await withManualRefresh(.lostSecond) { f in
            let peer = try other(f, name: "Other", expires: -60)
            let input = try batch([f.request, peer])
            let worker = RefreshAllAndPartialResults(current: { operation in
                operation == peer.plan.identity ? peer.plan.selection : f.request.plan.selection
            }, execute: { request in
                if request.plan.operationID == peer.plan.operationID { return try success(peer, f) }
                return try await f.workflow().execute(request)
            }, clock: f.runtime)
            let result = try await worker.refresh(input)
            XCTAssertFalse(result.isConfirmedSuccess)
            XCTAssertEqual(result.items.count, 2)
            guard case .completed(.renewed) = result.items[0].outcome,
                  case .completed(.recoveryRequired(let recovery, nil)) = result.items[1].outcome else { return XCTFail() }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertTrue(recovery.journal.hasUnresolvedEffects)
            XCTAssertEqual(recovery.journal.operationID, f.request.plan.operationID)
            XCTAssertEqual(result.items[0].operation, peer.plan.identity)
            let unchanged = try await f.read()
            XCTAssertEqual(unchanged, f.before)
        }
    }

    func testExpiryOrderingAndSelfLastAreStableAcrossPermutations() async throws {
        try await withManualRefresh { f in
            let early = try other(f, name: "Early", expires: -100)
            let late = try other(f, name: "Late", expires: 100)
            let missing = try other(f, name: "MissingExpiry", expires: nil)
            let selfApp = try other(f, name: "Self", expires: -200)
            for apps in [[late, selfApp, missing, early], [early, missing, selfApp, late], [selfApp, early, late, missing]] {
                let input = try batch(apps, selfID: selfApp.installed.installedApplicationID)
                XCTAssertEqual(input.applications.map { $0.installed.installedApplicationID },
                    [early, late, missing, selfApp].map { $0.installed.installedApplicationID })
                let order = BatchRefreshRecorder()
                let worker = RefreshAllAndPartialResults(current: { operation in
                    try XCTUnwrap(apps.first { $0.plan.identity == operation }).plan.selection
                }, execute: { request in
                    await order.record(request.plan.operationID)
                    return try success(request, f)
                }, clock: f.runtime)
                let result = try await worker.refresh(input)
                XCTAssertTrue(result.isConfirmedSuccess)
                let dispatched = await order.operations
                XCTAssertEqual(dispatched, input.applications.map { $0.plan.operationID })
            }
        }
    }

    func testFailureAndBlockedRepairNeverBecomeAggregateSuccessOrStopOtherApps() async throws {
        try await withManualRefresh { f in
            let apps = try ["First", "Second", "Third"].enumerated().map {
                try other(f, name: $0.element, expires: Double($0.offset))
            }
            let worker = RefreshAllAndPartialResults(current: { operation in
                try XCTUnwrap(apps.first { $0.plan.identity == operation }).plan.selection
            }, execute: { request in
                if request.plan.operationID == apps[0].plan.operationID { throw CocoaError(.fileReadUnknown) }
                if request.plan.operationID == apps[1].plan.operationID { return .blocked(.signerChanged, repair: .unavailable) }
                return try success(request, f)
            }, clock: f.runtime)
            let result = try await worker.refresh(batch(apps))
            XCTAssertFalse(result.isConfirmedSuccess)
            guard case .failed(let failure) = result.items[0].outcome,
                  case .completed(.blocked(.signerChanged, .unavailable)) = result.items[1].outcome,
                  case .completed(.renewed) = result.items[2].outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(failure.retry, .afterReconciliation)
            XCTAssertEqual(failure.operationID, apps[0].plan.operationID)
        }
    }

    func testInactiveAndMissingRecordsAreSkippedBeforeOwnerExecution() async throws {
        try await withManualRefresh { f in
            for activity in [InstalledApplicationActivity.inactive, .missing, .tombstone] {
                let peer = try other(f, name: activity.rawValue, activity: activity)
                let worker = RefreshAllAndPartialResults(current: { _ in
                    XCTFail("Inactive slot was read for refresh"); return peer.plan.selection
                }, execute: { _ in
                    XCTFail("Inactive slot was dispatched"); throw CocoaError(.fileReadUnknown)
                }, clock: f.runtime)
                let result = try await worker.refresh(batch([peer]))
                XCTAssertFalse(result.isConfirmedSuccess)
                guard case .skipped(let failure) = result.items[0].outcome else { return XCTFail() }
                XCTAssertEqual(failure.code, .unavailable)
            }
        }
    }

    func testWrongScopeDuplicateTargetsAndInvalidSelfAreRejectedBeforeDispatch() async throws {
        try await withManualRefresh { f in
            XCTAssertThrowsError(try batch([]))
            XCTAssertThrowsError(try batch([f.request, f.request]))
            XCTAssertThrowsError(try batch([f.request], selfID: .init(UUID())))
            let otherAccount = try Scope(installationID: .init(UUID()), accountID: f.before.scope.accountID,
                teamID: f.before.scope.teamID, deviceID: f.before.key.deviceID, appID: .installed(f.before.key))
            let selection = try SelectionContext(scope: otherAccount,
                selectedApplications: f.request.plan.selection.selectedApplications,
                configurationRevision: f.request.plan.selection.configurationRevision,
                generations: f.request.plan.selection.generations, interactionPolicy: .foreground,
                deadline: f.material.deadline)
            XCTAssertThrowsError(try RefreshAllAndPartialResults.Request(selection: selection,
                applications: [f.request], selfApplication: nil))
        }
    }

    func testWrongAppResultCannotConfirmAnotherAttempt() async throws {
        try await withManualRefresh { f in
            let peer = try other(f, name: "Peer")
            let worker = RefreshAllAndPartialResults(current: { _ in f.request.plan.selection },
                execute: { _ in try success(peer, f) }, clock: f.runtime)
            let result = try await worker.refresh(batch([f.request]))
            XCTAssertFalse(result.isConfirmedSuccess)
            guard case .failed(let failure) = result.items[0].outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertEqual(failure.operationID, f.request.plan.operationID)
            XCTAssertFalse(f.events.contains("profile-install"))
        }
    }

    func testStaleSelectionAfterSuspensionSkipsOnlyThatApp() async throws {
        try await withManualRefresh { f in
            let peer = try other(f, name: "Peer", expires: -30)
            let worker = RefreshAllAndPartialResults(current: { operation in
                if operation == peer.plan.identity { return f.request.plan.selection }
                return f.request.plan.selection
            }, execute: { request in try await f.workflow().execute(request) }, clock: f.runtime)
            let result = try await worker.refresh(batch([peer, f.request]))
            XCTAssertFalse(result.isConfirmedSuccess)
            guard case .skipped(let failure) = result.items[0].outcome,
                  case .completed(.renewed) = result.items[1].outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testCancellationRetainsCompletedAppAndSkipsTheRemainingBatch() async throws {
        try await withManualRefresh { f in
            let apps = try ["First", "Second"].enumerated().map {
                try other(f, name: $0.element, expires: Double($0.offset))
            }
            let recorder = BatchRefreshRecorder()
            let worker = RefreshAllAndPartialResults(current: { operation in
                try XCTUnwrap(apps.first { $0.plan.identity == operation }).plan.selection
            }, execute: { request in
                await recorder.record(request.plan.operationID)
                let value = try success(request, f)
                withUnsafeCurrentTask { $0?.cancel() }
                return value
            }, clock: f.runtime)
            let input = try batch(apps)
            let result = try await Task { try await worker.refresh(input) }.value
            XCTAssertFalse(result.isConfirmedSuccess)
            guard case .completed(.renewed) = result.items[0].outcome,
                  case .skipped(let failure) = result.items[1].outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .cancelled)
            let calls = await recorder.operations
            XCTAssertEqual(calls, [apps[0].plan.operationID])
        }
    }

    func testExpiredBatchAndRepeatInvocationDispatchNoNewOwnerWork() async throws {
        try await withManualRefresh { f in
            let input = try batch([f.request])
            f.runtime.expire()
            let worker = RefreshAllAndPartialResults(current: { _ in XCTFail(); return f.request.plan.selection },
                execute: { _ in XCTFail(); throw CocoaError(.fileReadUnknown) }, clock: f.runtime)
            let result = try await worker.refresh(input)
            guard case .skipped(let failure) = result.items[0].outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .deadlineExceeded)
            do { _ = try await worker.refresh(input); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
        }
    }

    func testCommitRollbackAndCleanupFailuresRetainExactPerAppRecovery() async throws {
        for mode in [ManualRefreshFixture.Mode.publishRollback, .drainFailure] {
            try await withManualRefresh(mode) { f in
                let worker = RefreshAllAndPartialResults(current: { _ in f.request.plan.selection },
                    execute: { request in try await f.workflow().execute(request) }, clock: f.runtime)
                let result = try await worker.refresh(batch([f.request]))
                XCTAssertFalse(result.isConfirmedSuccess)
                guard case .completed(.recoveryRequired(let recovery, nil)) = result.items[0].outcome else { return XCTFail() }
                XCTAssertEqual(recovery.journal.operationID, f.request.plan.operationID)
                XCTAssertEqual(recovery.confirmed.count, mode == .publishRollback ? 3 : 1)
                let saved = try await f.read()
                XCTAssertEqual(saved, f.before)
            }
        }
    }

    func testResultAndActualErrorsRedactEveryPrivateIdentity() async throws {
        try await withManualRefresh { f in
            let input = try batch([f.request])
            let worker = RefreshAllAndPartialResults(current: { _ in
                throw NSError(domain: "private-refresh-batch", code: 7794)
            }, execute: { _ in XCTFail(); throw CocoaError(.fileReadUnknown) }, clock: f.runtime)
            let result = try await worker.refresh(input)
            guard case .skipped(let failure) = result.items[0].outcome else { return XCTFail() }
            XCTAssertEqual(failure.backendCode, 7794)
            let text = "\(input) \(String(reflecting: input)) \(result) \(String(reflecting: result)) \(failure) \(String(reflecting: failure))"
            for value in ["private-refresh-batch", "7794", f.before.key.effectiveBundleID.rawValue,
                          f.before.scope.installationID.rawValue.uuidString, f.request.plan.operationID.rawValue.uuidString] {
                XCTAssertFalse(text.contains(value))
            }
        }
    }

}

private func batch(_ apps: [ManualAppRefresh.Request], selfID: InstalledAppID? = nil) throws
    -> RefreshAllAndPartialResults.Request {
    guard let first = apps.first else { throw BatchTestError.empty }
    let own = first.plan.selection
    let scope = try Scope(installationID: own.scope.installationID, accountID: own.scope.accountID,
        teamID: own.scope.teamID, deviceID: own.scope.deviceID,
        appID: apps.count == 1 ? own.scope.appID : nil)
    let selection = try SelectionContext(scope: scope, selectedApplications: apps.map {
        .installed(id: $0.installed.installedApplicationID, key: $0.installed.key, revision: $0.installed.revision)
    }, configurationRevision: own.configurationRevision, generations: own.generations,
        interactionPolicy: .foreground, deadline: own.deadline)
    return try .init(selection: selection, applications: apps, selfApplication: selfID)
}

private func other(_ f: ManualRefreshFixture, name: String, expires: Double? = 0,
                   activity: InstalledApplicationActivity = .active) throws -> ManualAppRefresh.Request {
    let base = f.request.plan
    let original = try XCTUnwrap(base.provisionPlan?.authorization)
    let bundle = EffectiveBundleID(rawValue: "example.private." + name)
    let key = InstalledApplicationKey(deviceID: f.before.key.deviceID, effectiveBundleID: bundle)
    let scope = try Scope(installationID: f.before.scope.installationID, accountID: f.before.scope.accountID,
        teamID: f.before.scope.teamID, deviceID: key.deviceID, appID: .installed(key))
    let accountTeam = try AccountTeamScope(scope: scope, generations: base.selection.generations)
    let operation = f.material.base.newOperation()
    let context = try FrozenContext(operationID: operation.operationID, scope: scope,
        configurationRevision: base.selection.configurationRevision, generations: base.selection.generations,
        deadline: base.operationPlan.context.deadline, interactionPolicy: .foreground)
    let installed = try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: key,
        revision: .init(rawValue: 1), scope: scope, mainBundlePath: .init(rawValue: "Payload/" + name + ".app"),
        originalMainBundleID: .init(rawValue: bundle.rawValue), extensions: [], signer: f.before.signer,
        profileBindings: [], version: "1", installedAt: InstallMaterialFixture.wall.addingTimeInterval(-120),
        expiresAt: expires.map { InstallMaterialFixture.wall.addingTimeInterval($0) }, activity: activity,
        evidence: .init(level: .independentlyObserved))
    let target = try BundleTarget(path: installed.mainBundlePath, kind: .application,
        originalBundleID: installed.originalMainBundleID, effectiveBundleID: bundle, entitlements: .init(entries: []))
    let provision = try ProvisionRequest(scope: accountTeam, expectedDevice: original.expectedDevice,
        identity: original.identity, identityReport: original.identityReport, targetGraph: [target],
        portalSnapshots: original.portalSnapshots.map {
            try PortalSnapshot(scope: accountTeam, kind: $0.kind, revision: $0.revision, page: $0.page,
                resources: $0.resources, nextPage: $0.nextPage, fetchedAt: $0.fetchedAt)
        },
        operation: operation, context: context, deadline: base.selection.deadline)
    let authorization = BundleAuthorizationPlan(request: provision, planRevision: original.planRevision)
    let plan = try OperationPlan(kind: .profileRefresh, context: context, requestID: XCTUnwrap(operation.requestID),
        version: base.operationPlan.version, deadline: base.selection.deadline)
    let selection = try SelectionContext(scope: scope, selectedApplications: [.installed(id: installed.installedApplicationID,
        key: key, revision: installed.revision)], configurationRevision: base.selection.configurationRevision,
        generations: base.selection.generations, interactionPolicy: .foreground, deadline: base.selection.deadline)
    let expected = try InstalledApplicationExpectation(installedApplicationID: installed.installedApplicationID,
        key: key, revision: installed.revision, originalMainBundleID: installed.originalMainBundleID,
        signer: installed.signer, extensionBundleIDs: [])
    let app = try AppPlan(command: .profileRefresh(trigger: .init(UUID())), selection: selection, operationPlan: plan,
        attemptID: operation.attemptID, expectedInstalledApplications: [expected], capabilitySnapshots: base.capabilitySnapshots,
        provisionPlan: .init(authorization: authorization, profileSources: [.init(targetPath: target.path, source: .acquireNew)]),
        issuedAt: f.runtime.now())
    return try .init(plan: app, installed: installed, identity: f.identity)
}

private func success(_ request: ManualAppRefresh.Request, _ f: ManualRefreshFixture) throws -> ManualAppRefresh.Result {
    let authorization = try XCTUnwrap(request.plan.provisionPlan?.authorization)
    let target = try XCTUnwrap(authorization.targets.first)
    let template = f.material.profiles[0]
    let profile = try ProvisioningProfile(profileID: template.profileID, profileUUID: UUID(),
        accountTeam: template.accountTeam, bundlePattern: .exact(target.effectiveBundleID),
        createdAt: template.createdAt, expiresAt: template.expiresAt, certificateIDs: template.certificateIDs,
        deviceIdentifiers: template.deviceIdentifiers, appGroups: [], capabilities: [], entitlements: .init(entries: []),
        signatureTrust: template.signatureTrust, trustEvidence: template.trustEvidence)
    let binding = try InstalledProfileBinding(scope: authorization.scope, application: request.installed.key,
        device: authorization.expectedDevice, target: target, profileID: profile.profileID, profileUUID: profile.profileUUID,
        identity: authorization.identity, certificateID: authorization.identity.signingKey.certificateID,
        revision: .init(rawValue: 2))
    var state = try OperationSnapshot(plan: request.plan.operationPlan, attemptID: request.plan.attemptID)
    func advance(_ payload: OperationEventPayload) throws {
        state = try OperationReducer().reduce(state, .init(operationID: state.operationID,
            attemptID: state.attemptID, expectedRevision: state.revision, payload: payload))
    }
    try advance(.transition(to: .queued, evidence: .planAdmitted(.init(requestID: state.plan.requestID,
        version: state.plan.version, disposition: .accepted, at: f.runtime.now()))))
    try advance(.transition(to: .running, evidence: .readiness(.init(dependencies: .satisfied, conflictLock: .satisfied,
        preconditions: .satisfied, currentGenerations: state.generations, at: f.runtime.now()))))
    let intent = EffectIntent(operationID: state.operationID, effectID: .init(UUID()), attemptID: state.attemptID,
        planVersion: state.plan.version, kind: .profileMutation, scope: state.scope, generations: state.generations,
        subjectIDs: [.profile(profile.profileID), .installedApplication(request.installed.key)],
        desiredDigest: profile.profileID.digest, deadline: state.plan.deadline, requiresObservation: true)
    try advance(.effectIntended(intent, at: f.runtime.now()))
    try advance(.effectSubmitted(effectID: intent.effectID, attemptID: state.attemptID, at: f.runtime.now()))
    let receipt = EffectReceipt(operationID: state.operationID, effectID: intent.effectID, scope: state.scope,
        generations: state.generations, subjectIDs: intent.subjectIDs, recordedAt: InstallMaterialFixture.wall,
        certainty: .confirmed, evidence: .init(level: .independentlyObserved,
            expectedDigest: profile.profileID.digest, actualDigest: profile.profileID.digest))
    let observation = Observation(id: .init(UUID()), operationID: state.operationID, effectID: intent.effectID,
        scope: state.scope, generations: state.generations, subjectIDs: intent.subjectIDs,
        observedAt: InstallMaterialFixture.wall, evidence: receipt.evidence)
    try advance(.effectAcknowledged(receipt, attemptID: state.attemptID))
    try advance(.effectObserved(observation, attemptID: state.attemptID))
    let proof = OperationCommitReceipt(operationID: state.operationID, attemptID: state.attemptID, planVersion: state.plan.version,
        observedEffectIDs: [intent.effectID], outcomeDigest: state.plan.version.digest, committedAt: InstallMaterialFixture.wall)
    let event = OperationEvent(operationID: state.operationID, attemptID: state.attemptID, expectedRevision: state.revision,
        payload: .transition(to: .succeeded, evidence: .committed(proof, at: f.runtime.now())))
    let envelope = try CommittedOperationEvent(before: state, event: event, committedSnapshot: OperationReducer().reduce(state, event))
    let before = request.installed
    let record = try InstalledApplicationRecord(installedApplicationID: before.installedApplicationID, key: before.key,
        revision: .init(rawValue: 2), scope: before.scope, mainBundlePath: before.mainBundlePath,
        originalMainBundleID: before.originalMainBundleID, extensions: [], signer: before.signer, profileBindings: [binding],
        version: before.version, installedAt: before.installedAt, lastRefreshAt: InstallMaterialFixture.wall,
        expiresAt: profile.expiresAt, activity: before.activity, evidence: receipt.evidence)
    let installed = try AppInstalledStateSnapshot(operationID: state.operationID, scope: state.scope,
        generations: state.generations, key: before.key, presence: .present, currentRecord: record,
        lastKnownGoodRecord: before, observedAt: InstallMaterialFixture.wall, evidence: receipt.evidence)
    return .renewed(envelope, installed, [.init(binding: binding, profile: profile, receipt: receipt, observation: observation)])
}

private actor BatchRefreshRecorder {
    private(set) var operations: [OperationID] = []
    func record(_ id: OperationID) { operations.append(id) }
}

private enum BatchTestError: Error { case empty }
