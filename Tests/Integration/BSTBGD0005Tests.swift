import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTBGD0005Tests: XCTestCase {
    func testDefaultShortcutRequestsPreserveTheAcceptedNames() throws {
        let configuration = try configuration()
        XCTAssertFalse(configuration.isCellularRefreshEnabled)
        for (name, expected) in [(configuration.turnOffDataShortcutName, "TurnOffData"),
                                 (configuration.turnOnDataShortcutName, "TurnOnData")] {
            let url = try CellularShortcutAdapter.requestURL(for: name)
            let value = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(value.scheme, "shortcuts")
            XCTAssertEqual(value.host, "run-shortcut")
            XCTAssertEqual(value.queryItems, [URLQueryItem(name: "name", value: expected)])
            XCTAssertNil(value.user); XCTAssertNil(value.password)
            XCTAssertNil(value.fragment); XCTAssertNil(value.port)
        }
    }

    func testShortcutQueryCharactersRemainOneLiteralName() throws {
        let name = "PRIVATE cellular & input=text #? café 日本"
        let configuration = try configuration(name: name)
        let url = try CellularShortcutAdapter.requestURL(for: configuration.turnOnDataShortcutName)
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)).queryItems
        XCTAssertEqual(query, [URLQueryItem(name: "name", value: name)])
        XCTAssertNil(url.fragment)
    }

    func testWrongTypedShortcutPreferenceIsRejectedBeforeRequestConstruction() throws {
        XCTAssertThrowsError(try configuration(value: SettingValue(boolean: true))) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testFrozenShortcutRequestDoesNotChangeAfterANewerPreference() throws {
        let previous = try configuration(name: "PRIVATE original", revision: 3)
        let url = try CellularShortcutAdapter.requestURL(for: previous.turnOnDataShortcutName)
        let updated = try configuration(name: "PRIVATE updated", revision: 4)
        XCTAssertNotEqual(url, try CellularShortcutAdapter.requestURL(for: updated.turnOnDataShortcutName))
        XCTAssertEqual(previous.revision.rawValue, 3)
        XCTAssertEqual(previous.turnOnDataShortcutName.value, "PRIVATE original")
    }


    @MainActor
    func testRealM11SingleAndDeferredBatchKeepExactResultsAndUseOneWindow() async throws {
        for batch in [false, true] {
            try await withRenewal { f in
                let system = try CellularSystem(f)
                var jobs = [system.job]
                if batch {
                    let second = try await RenewalFixture(mode: .success, alongside: f)
                    jobs.append(try .init(owner: second.workflow(), request: second.request))
                }
                let outcome = await system.service().refresh(jobs, deadline: system.deadline)
                XCTAssertNil(outcome.failure)
                XCTAssertEqual(outcome.restoration, .restored)
                XCTAssertEqual(system.pauses, [1_000_000_000, 1_000_000_000])
                XCTAssertEqual(system.calls, ["TurnOffData", "PRIVATE On"])
                XCTAssertEqual(outcome.applications.count, jobs.count)
                for job in jobs {
                    guard case .committed(let event, _, let confirmations) = outcome.applications[job.work.operationID] else {
                        return XCTFail("Missing exact M11 event")
                    }
                    XCTAssertEqual(event.operationID, job.work.operationID)
                    XCTAssertEqual(confirmations.count, 3)
                }
                let active = try await system.journal.pendingCellularRestoration()
                XCTAssertNil(active)
            }
        }
    }

    @MainActor
    func testCancellationAfterOffDrainsAndRestoresWithoutSubmittingProfiles() async throws {
        try await withRenewal { f in
            let system = try CellularSystem(f)
            system.afterOff = { withUnsafeCurrentTask { $0?.cancel() } }
            let outcome = await Task { await system.service().refresh([system.job], deadline: system.deadline) }.value
            XCTAssertEqual(outcome.failure?.code, .cancelled)
            XCTAssertEqual(outcome.restoration, .restored)
            XCTAssertEqual(system.calls, ["TurnOffData", "PRIVATE On"])
            XCTAssertEqual(f.events, ["drain", "drain", "drain"])
        }
    }
    @MainActor
    func testOriginalDisabledNeverTurnsOnAndWifiIgnoresCellularAvailability() async throws {
        for wifi in [false, true] {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                s.state = wifi ? nil : .disabled
                s.route = wifi ? .wifi : .cellularLocalDevVPN
                s.configuration = try CellularSystem.settings(s.job.work, enabled: !wifi)
                s.available = []
                let outcome = await s.service().refresh([s.job], deadline: s.deadline)
                XCTAssertNil(outcome.failure)
                XCTAssertEqual(outcome.restoration, .notRequired)
                XCTAssertTrue(s.calls.isEmpty)
                XCTAssertEqual(f.events.last, "publish")
            }
        }
    }

    @MainActor
    func testOptInShortcutsAuthorityOriginalStateAndRouteAreAllRequired() async throws {
        try await withRenewal { f in
            for index in 0...9 {
                let s = try CellularSystem(f)
                switch index {
                case 0: s.configuration = try CellularSystem.settings(s.job.work, enabled: false)
                case 1: s.state = nil
                case 2: s.available.remove(s.configuration.turnOnDataShortcutName)
                case 3: s.available.remove(s.configuration.turnOffDataShortcutName)
                case 4: s.configuration = try CellularSystem.settings(s.job.work, name: "TurnOffData")
                case 5: s.route = .proxy
                case 6: s.route = .cellularWireGuard
                case 7: s.route = .unavailable
                case 8: s.authorized = false
                default: s.configuration = try CellularSystem.settings(s.job.work, revision: 1)
                }
                let outcome = await s.service().refresh([s.job], deadline: s.deadline)
                XCTAssertNotNil(outcome.failure)
                XCTAssertTrue(s.calls.isEmpty)
                XCTAssertTrue(f.events.isEmpty)
                let active = try await s.journal.pendingCellularRestoration()
                XCTAssertNil(active)
            }
        }
    }

    @MainActor
    func testOffFailureBeforeHandoffAndUnknownAfterHandoffPreserveLastGood() async throws {
        for launch in [CellularShortcutLaunch.notSubmitted, .unknown, .declined] {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                s.off = launch
                let outcome = await s.service().refresh([s.job], deadline: s.deadline)
                XCTAssertEqual(outcome.off, launch)
                XCTAssertEqual(outcome.failure?.code, launch == .unknown ? .unknownOutcome : .unavailable)
                XCTAssertEqual(outcome.restoration, launch == .notSubmitted ? .notRequired : .restored)
                XCTAssertEqual(s.calls, launch == .notSubmitted ? [] : ["TurnOffData", "PRIVATE On"])
                let snapshot = try await f.read()
                XCTAssertEqual(snapshot, f.before)
                XCTAssertEqual(f.events, ["drain", "drain", "drain"])
            }
        }
    }

    @MainActor
    func testAckWithoutTransitionTimesOutAndNeverResubmits() async throws {
        try await withRenewal { f in
            let s = try CellularSystem(f)
            s.changeOff = false
            let outcome = await s.service().refresh([s.job], deadline: s.deadline)
            XCTAssertEqual(outcome.failure?.code, .unknownOutcome)
            XCTAssertEqual(outcome.restoration, .pendingUserAction)
            XCTAssertEqual(s.pauses.filter { $0 == 200_000_000 }.count, 10)
            let pending = await s.service().reconcile(deadline: s.deadline)
            XCTAssertEqual(pending, .pendingUserAction)
            XCTAssertEqual(s.calls, ["TurnOffData"])
            s.state = .disabled
            s.origin = .shortcut(s.job.work.identity)
            let recovered = await s.service().reconcile(deadline: s.deadline)
            XCTAssertEqual(recovered, .restored)
            XCTAssertEqual(s.calls, ["TurnOffData", "PRIVATE On"])
        }
    }

    @MainActor
    func testUnconfirmedOnKeepsCommittedOutcomeAndLaterReadbackClosesOnce() async throws {
        for launch in [CellularShortcutLaunch.unknown, .acknowledged, .declined] {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                s.changeOn = false
                s.on = launch
                let outcome = await s.service().refresh([s.job], deadline: s.deadline)
                guard case .committed = outcome.applications[s.job.work.operationID] else {
                    return XCTFail("Restoration obscured committed renewal")
                }
                XCTAssertEqual(outcome.restoration, .pendingUserAction)
                let unanswered = await s.service().reconcile(deadline: s.deadline)
                XCTAssertEqual(unanswered, .pendingUserAction)
                s.state = .enabled
                s.origin = .shortcut(f.storage.newOperation())
                let stale = await s.service().reconcile(deadline: s.deadline)
                XCTAssertEqual(stale, .pendingUserAction)
                s.origin = .shortcut(s.job.work.identity)
                let confirmed = await s.service().reconcile(deadline: s.deadline)
                XCTAssertEqual(confirmed, .restored)
                let repeatObservation = await s.service().reconcile(deadline: s.deadline)
                XCTAssertEqual(repeatObservation, .notRequired)
                XCTAssertEqual(s.calls, ["TurnOffData", "PRIVATE On"])
            }
        }
    }

    @MainActor
    func testUserChangeStaleRouteAndUnavailableAuthorityNeverForceOn() async throws {
        for mode in 0...3 {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                s.afterOff = { [unowned s] in
                    switch mode {
                    case 0: s.origin = .user
                    case 1: s.generation = .init(rawValue: 4)
                    case 2: s.authorized = false
                    default: s.route = .cellularWireGuard
                    }
                }
                let result = await s.service().refresh([s.job], deadline: s.deadline)
                XCTAssertEqual(result.restoration, .pendingUserAction)
                XCTAssertEqual(result.failure?.code, .staleGeneration)
                let active = try await s.journal.pendingCellularRestoration()
                XCTAssertEqual(active?.plan.work, s.job.work)
                XCTAssertEqual(s.calls, ["TurnOffData"])
                XCTAssertFalse(f.events.contains("perform"))
            }
        }
    }

    @MainActor
    func testNewPreferenceDoesNotReplaceFrozenCleanupOrPermitStaleInstall() async throws {
        try await withRenewal { f in
            let s = try CellularSystem(f)
            s.configuration = try CellularSystem.settings(s.job.work, off: 0.125, on: 0.25)
            XCTAssertThrowsError(try CellularSystem.settings(s.job.work, off: 30.1))
            s.afterOff = { [unowned s] in
                s.configuration = try CellularSystem.settings(s.job.work, revision: 7, name: "PRIVATE new")
            }
            let result = await s.service().refresh([s.job], deadline: s.deadline)
            XCTAssertEqual(result.failure?.code, .staleGeneration)
            XCTAssertEqual(result.restoration, .restored)
            XCTAssertEqual(s.calls, ["TurnOffData", "PRIVATE On"])
            XCTAssertEqual(s.pauses, [125_000_000, 250_000_000])
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    @MainActor
    func testBatchPartialApplicationFailureStillRestoresAndKeepsEarlierCommit() async throws {
        try await withRenewal { f in
            let s = try CellularSystem(f)
            let second = try await RenewalFixture(mode: .lostSecond, alongside: f)
            let job = try Choreography.Job(owner: second.workflow(), request: second.request)
            let result = await s.service().refresh([s.job, job], deadline: s.deadline)
            guard case .committed = result.applications[s.job.work.operationID],
                  case .recoveryRequired(let recovery) = result.applications[job.work.operationID] else {
                return XCTFail("Expected independent per-application results")
            }
            XCTAssertEqual(recovery.confirmed.count, 1)
            let previous = try await second.read()
            XCTAssertEqual(previous, second.before)
            XCTAssertEqual(s.calls, ["TurnOffData", "PRIVATE On"])
            XCTAssertEqual(result.restoration, .restored)
        }
    }

    @MainActor
    func testRejectedAdmissionRollbackAndLostSaveAcknowledgementCannotLaunch() async throws {
        for fault in [PrivateStoreFault.diskFullBeforeSave, .failAfterFirstMutation, .unknownBeforeSave, .unknownAfterSave] {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                await f.store.armFaultForTesting(fault)
                let result = await s.service().refresh([s.job], deadline: s.deadline)
                XCTAssertEqual(result.failure?.code, fault == .unknownBeforeSave || fault == .unknownAfterSave
                               ? .unknownOutcome : .persistenceFailure)
                XCTAssertTrue(s.calls.isEmpty)
                let active = try await s.journal.pendingCellularRestoration()
                XCTAssertEqual(active?.phase, fault == .unknownAfterSave ? .reserved : nil)
                let recovery = await s.service().reconcile(deadline: s.deadline)
                XCTAssertEqual(recovery, .notRequired)
                let cleared = try await s.journal.pendingCellularRestoration()
                XCTAssertNil(cleared)
                XCTAssertTrue(s.calls.isEmpty)
            }
        }
    }

    @MainActor
    func testReopenAtEveryWriteAheadBoundaryPreservesOriginalAndNeverRepeats() async throws {
        typealias Phase = CellularRestorationRecord.Phase
        let phases: [Phase] = [.reserved, .offRequested, .offAcknowledged, .offObserved, .onRequested, .onAcknowledged]
        for boundary in phases {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                let plan = try s.plan(f)
                try await s.journal.commitCellularRestoration(.reserve(plan), deadline: s.deadline)
                var row = try await s.journal.pendingCellularRestoration()
                for phase in phases.dropFirst() where row?.phase != boundary {
                    try await s.journal.commitCellularRestoration(.advance(XCTUnwrap(row), phase), deadline: s.deadline)
                    row = try await s.journal.pendingCellularRestoration()
                }
                try await f.store.close()
                let reopened = try await f.storage.open(version: f.schema.version)
                let journal = OperationJournalStore(store: reopened, schema: f.schema)
                let recovered = try await journal.pendingCellularRestoration()
                XCTAssertEqual(recovered, row)
                XCTAssertEqual(recovered?.phase, boundary)
                XCTAssertEqual(recovered?.plan, plan)
                let service = s.service(journal)
                s.state = .disabled
                s.origin = .shortcut(plan.work.identity)
                let cleanup = await service.reconcile(deadline: s.deadline)
                if boundary == .onRequested || boundary == .onAcknowledged {
                    XCTAssertEqual(cleanup, .pendingUserAction)
                    XCTAssertTrue(s.calls.isEmpty)
                    s.state = .enabled
                    let confirmed = await service.reconcile(deadline: s.deadline)
                    XCTAssertEqual(confirmed, .restored)
                } else {
                    XCTAssertEqual(cleanup, boundary == .reserved ? .notRequired : .restored)
                    XCTAssertEqual(s.calls, boundary == .reserved ? [] : ["PRIVATE On"])
                }
                let active = try await journal.pendingCellularRestoration()
                XCTAssertNil(active)
                do {
                    try await journal.commitCellularRestoration(.reserve(plan), deadline: s.deadline)
                    XCTFail("Replayed completed operation")
                } catch let error as Failure { XCTAssertEqual(error.code, .duplicateIdentity) }
                try await reopened.close()
            }
        }
    }

    @MainActor
    func testTwoWritersCompeteForOneInstallationReservationAndStaleCASLoses() async throws {
        try await withRenewal { f in
            let second = try await RenewalFixture(mode: .success, alongside: f)
            let a = try CellularSystem(f)
            let b = try CellularSystem(second)
            let peer = OperationJournalStore(store: f.store, schema: f.schema)
            let pa = try a.plan(f), pb = try b.plan(second)
            let first = Task { try await a.journal.commitCellularRestoration(.reserve(pa), deadline: a.deadline) }
            let rival = Task { try await peer.commitCellularRestoration(.reserve(pb), deadline: b.deadline) }
            var accepted = 0
            for candidate in [first, rival] {
                do { try await candidate.value; accepted += 1 }
                catch let error as Failure { XCTAssertEqual(error.code, .conflictingIdentity) }
            }
            XCTAssertEqual(accepted, 1)
            let current = try await peer.pendingCellularRestoration()
            let winner = try XCTUnwrap(current)
            XCTAssertTrue(winner.plan == pa || winner.plan == pb)
            try await a.journal.commitCellularRestoration(.advance(winner, .offRequested), deadline: a.deadline)
            do {
                try await peer.commitCellularRestoration(.finish(winner, .notSubmitted), deadline: b.deadline)
                XCTFail("Stale revision cleared a newer claim")
            } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
            let live = try await peer.pendingCellularRestoration()
            XCTAssertEqual(live?.phase, .offRequested)
        }
    }

    @MainActor
    func testWrongScopeAttemptAndGenerationsFailWithoutLeakingIdentifiers() async throws {
        try await withRenewal { f in
            let s = try CellularSystem(f)
            let w = s.job.work
            let wrongScope = try Scope(installationID: w.scope.installationID, deviceID: w.scope.deviceID)
            let badAttempt = OperationIdentity(operationID: w.operationID, attemptID: .init(UUID()), requestID: w.requestID)
            for ref in try [
                BackgroundWorkReference(identity: w.identity, kind: .profileRefresh, scope: wrongScope, generations: w.generations),
                BackgroundWorkReference(identity: badAttempt, kind: .profileRefresh, scope: w.scope, generations: w.generations),
                BackgroundWorkReference(identity: w.identity, kind: .profileRefresh, scope: w.scope,
                                        generations: .init(device: .init(rawValue: 99)))
            ] {
                let plan = try s.plan(f, work: ref)
                do {
                    try await s.journal.commitCellularRestoration(.reserve(plan), deadline: s.deadline)
                    XCTFail("Invalid M11 binding")
                } catch let failure as Failure {
                    XCTAssertEqual(failure.code, .staleGeneration)
                    let text = "\(failure) \(String(reflecting: failure)) \(plan) \(String(reflecting: plan))"
                    for sentinel in ["PRIVATE", w.scope.installationID.rawValue.uuidString, w.requestID.rawValue.uuidString] {
                        XCTAssertFalse(text.contains(sentinel))
                    }
                }
                s.returnedWork = ref
                let outcome = await s.service().refresh([s.job], deadline: s.deadline)
                XCTAssertEqual(outcome.failure?.code, .staleGeneration)
                XCTAssertTrue(s.calls.isEmpty)
            }
        }
    }

    func testWriter28UpgradePreservesExistingStoreAndOldWriterRefusesNewProtocol() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let old = try await f.open(version: 28)
        let oldSchema = try StoreSchema(id: f.schemaID, version: 28, minimumReadableVersion: 1)
        let journal = OperationJournalStore(store: old, schema: oldSchema)
        do {
            _ = try await journal.pendingCellularRestoration()
            XCTFail("Expected writer boundary")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
        try await old.close()
        let current = try await f.open(version: 29)
        let schema = try StoreSchema(id: f.schemaID, version: 29, minimumReadableVersion: 1)
        let active = try await OperationJournalStore(store: current, schema: schema).pendingCellularRestoration()
        XCTAssertNil(active)
        try await current.close()
        let previous = PrivateStore(rootURL: f.root, installationID: f.installation, clock: f.clock)
        let status = try await previous.open(oldSchema)
        XCTAssertEqual(status, .unsupportedSchema(actualVersion: 29))
        try await previous.close()
    }

    @MainActor
    func testExpiredBudgetBeforeAndDuringOffAndFreshOpportunityAfterExpiry() async throws {
        try await withRenewal { f in
            let s = try CellularSystem(f)
            let expired = MonotonicDeadline(instant: s.clock.now())
            let rejected = await s.service().refresh([s.job], deadline: expired)
            XCTAssertEqual(rejected.failure?.code, .deadlineExceeded)
            XCTAssertTrue(s.calls.isEmpty)
            let short = MonotonicDeadline(instant: .init(uptimeNanoseconds: 50))
            let interrupted = await s.service().refresh([s.job], deadline: short)
            XCTAssertEqual(interrupted.failure?.code, .deadlineExceeded)
            XCTAssertEqual(interrupted.restoration, .pendingUserAction)
            let recovery = await s.service().reconcile(deadline: s.deadline)
            XCTAssertEqual(recovery, .restored)
            XCTAssertEqual(s.calls, ["TurnOffData", "PRIVATE On"])
        }
    }

    @MainActor
    func testSystemClientCallbackOnceLateAndCancelledBeforeDispatch() async throws {
        let clock = ArtifactRepositoryClock()
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 1_000_000_000))
        let settings = try configuration()
        var opens = 0
        let adapter = CellularShortcutLauncher(clock: clock) { _, completion in
            opens += 1
            completion(true)
            completion(false)
        }
        let rejected = await adapter.launch(settings.turnOffDataShortcutName, deadline: deadline) { false }
        XCTAssertEqual(rejected, .notSubmitted)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await adapter.launch(settings.turnOffDataShortcutName, deadline: deadline) { true }
        }.value
        XCTAssertEqual(cancelled, .notSubmitted)
        let ack = await adapter.launch(settings.turnOffDataShortcutName, deadline: deadline) { true }
        XCTAssertEqual(ack, .acknowledged)
        var late: (@Sendable (Bool) -> Void)?
        let missing = CellularShortcutLauncher(clock: clock) { _, completion in
            opens += 1
            late = completion
        }
        let unknown = await missing.launch(settings.turnOnDataShortcutName,
            deadline: .init(instant: .init(uptimeNanoseconds: 11))) { true }
        XCTAssertEqual(unknown, .unknown)
        late?(true)
        late?(false)
        XCTAssertEqual(opens, 2)
    }


    @MainActor
    func testGenerationChangeWhilePreparingUntoggledRefreshPreventsInstallation() async throws {
        for wifi in [true, false] {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                s.state = .disabled
                if wifi { s.route = .wifi }
                var reads = 0
                s.onRead = { [unowned s] in
                    reads += 1
                    if reads == 3 { s.generation = .init(rawValue: 4) }
                }
                let result = await s.service().refresh([s.job], deadline: s.deadline)
                XCTAssertEqual(result.failure?.code, .staleGeneration)
                XCTAssertFalse(f.events.contains("publish"))
                XCTAssertTrue(s.calls.isEmpty)
            }
        }
    }

    @MainActor
    func testBothDelayOverridesEnforceArchitecturalBoundary() async throws {
        try await withRenewal { f in
            let s = try CellularSystem(f)
            let accepted = try CellularSystem.settings(s.job.work, off: 0, on: 30)
            XCTAssertEqual(accepted.effectiveTurnOffDataBaseDelay, 0)
            XCTAssertEqual(accepted.effectiveTurnOnDataBaseDelay, 30)
            XCTAssertThrowsError(try CellularSystem.settings(s.job.work, off: Double(30).nextUp))
            XCTAssertThrowsError(try CellularSystem.settings(s.job.work, on: Double(30).nextUp))
        }
    }

    @MainActor
    func testIndependentWifiDuringPendingRestorationLeavesOriginalUntouched() async throws {
        try await withRenewal { f in
            let a = try CellularSystem(f)
            let second = try await RenewalFixture(mode: .success, alongside: f)
            let b = try CellularSystem(second)
            let plan = try a.plan(f)
            try await a.journal.commitCellularRestoration(.reserve(plan), deadline: a.deadline)
            let initial = try await a.journal.pendingCellularRestoration()
            b.route = .wifi
            b.state = nil
            let result = await b.service().refresh([b.job], deadline: b.deadline)
            XCTAssertNil(result.failure)
            XCTAssertEqual(second.events.last, "publish")
            let current = try await b.journal.pendingCellularRestoration()
            XCTAssertEqual(current, initial)
            XCTAssertTrue(b.calls.isEmpty)
        }
    }

    @MainActor
    func testFailedCleanupSavePreservesCommittedProfilesAndCannotRepeatHandoff() async throws {
        for fault in [PrivateStoreFault.saveFailedBeforeCommit, .unknownAfterSave] {
            try await withRenewal { f in
                let s = try CellularSystem(f)
                s.afterOn = { await f.store.armFaultForTesting(fault) }
                let result = await s.service().refresh([s.job], deadline: s.deadline)
                guard case .committed(let event, _, _) = result.applications[s.job.work.operationID] else {
                    return XCTFail("Unconfirmed cleanup obscured confirmed M11 result")
                }
                XCTAssertEqual(event.operationID, s.job.work.operationID)
                XCTAssertEqual(result.restoration, .pendingUserAction)
                let active = try await s.journal.pendingCellularRestoration()
                XCTAssertEqual(active?.phase, fault == .unknownAfterSave ? .onAcknowledged : .onRequested)
                let recovered = await s.service().reconcile(deadline: s.deadline)
                XCTAssertEqual(recovered, .restored)
                XCTAssertEqual(s.calls, ["TurnOffData", "PRIVATE On"])
            }
        }
    }

    @MainActor
    func testStaleOperationRevisionAndRevocationAtOffHandoffCannotIssueEffects() async throws {
        try await withRenewal { f in
            let s = try CellularSystem(f)
            let invalid = try CellularRestorationPlan(work: s.job.work, originalState: .enabled,
                operationRevision: .init(rawValue: 998), routeGeneration: s.generation, configuration: s.configuration)
            do {
                try await s.journal.commitCellularRestoration(.reserve(invalid), deadline: s.deadline)
                XCTFail("Admitted stale operation")
            } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
            s.beforeLaunch = { [unowned s] in s.authorized = false }
            let result = await s.service().refresh([s.job], deadline: s.deadline)
            XCTAssertEqual(result.off, .notSubmitted)
            XCTAssertEqual(result.restoration, .notRequired)
            XCTAssertTrue(s.calls.isEmpty)
            XCTAssertFalse(f.events.contains("perform"))
            let active = try await s.journal.pendingCellularRestoration()
            XCTAssertNil(active)
        }
    }

    private func configuration(name: String? = nil, value: SettingValue? = nil,
                               revision: UInt64 = 2) throws -> M14BackgroundConfiguration {
        let scope = try SettingScope(identity: Scope(installationID: .init(UUID())))
        let setting = try value ?? name.map { try SettingValue(string: $0) }
        let rows = try setting.map {
            [ConfigurationSetting(identity: SettingIdentity(id: try SettingID("SET-047"), scope: scope),
                value: $0, businessOwner: .background)]
        } ?? []
        let snapshot = try ConfigSnapshot(id: .init(scope: scope.identity, schemaVersion: SettingSchema.v1Version,
            revision: .init(rawValue: revision)), scope: scope, settings: rows)
        return try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: scope)
    }
}

private typealias Choreography = CellularRefreshChoreography

@MainActor
private final class CellularSystem: CellularShortcutClient {
    let job: Choreography.Job
    let journal: OperationJournalStore
    let clock: ArtifactRepositoryClock
    let deadline: MonotonicDeadline
    var configuration: M14BackgroundConfiguration
    var available: Set<M14ShortcutName>
    var state: CellularConnectivityState? = .enabled
    var route: Choreography.Route = .cellularLocalDevVPN
    var generation = ScopeGeneration(rawValue: 3)
    var origin: Choreography.Reading.Origin = .stable
    var authorized = true
    var ready = true
    var calls: [String] = []
    var pauses: [UInt64] = []
    var off: CellularShortcutLaunch = .acknowledged
    var on: CellularShortcutLaunch = .acknowledged
    var changeOff = true
    var changeOn = true
    var afterOff: (() throws -> Void)?
    var beforeLaunch: (() -> Void)?
    var afterOn: (() async -> Void)?
    var returnedWork: BackgroundWorkReference?
    var onRead: (() -> Void)?

    init(_ f: RenewalFixture) throws {
        job = try .init(owner: f.workflow(), request: f.request)
        journal = .init(store: f.store, schema: f.schema)
        clock = f.storage.clock
        deadline = f.storage.deadline
        configuration = try Self.settings(job.work)
        available = [configuration.turnOffDataShortcutName, configuration.turnOnDataShortcutName]
    }

    static func settings(_ work: BackgroundWorkReference, enabled: Bool = true, revision: UInt64 = 0,
                         name: String = "PRIVATE On", off: Double? = nil, on: Double? = nil) throws
        -> M14BackgroundConfiguration {
        let scope = try SettingScope(identity: Scope(installationID: work.scope.installationID))
        func setting(_ raw: String, _ value: SettingValue) throws -> ConfigurationSetting {
            .init(identity: .init(id: try SettingID(raw), scope: scope), value: value, businessOwner: .background)
        }
        var values = try [setting("SET-093", .init(boolean: enabled)), setting("SET-047", .init(string: name))]
        if let off { values.append(try setting("SET-101", .init(decimal: off))) }
        if let on { values.append(try setting("SET-102", .init(decimal: on))) }
        let snapshot = try ConfigSnapshot(id: .init(scope: scope.identity, schemaVersion: 1,
            revision: .init(rawValue: revision)), scope: scope, settings: values)
        return try .init(snapshot: snapshot, expectedScope: scope)
    }

    func plan(_ f: RenewalFixture, work: BackgroundWorkReference? = nil) throws -> CellularRestorationPlan {
        try .init(work: work ?? job.work, originalState: .enabled, operationRevision: f.request.journal.revision,
                  routeGeneration: generation, configuration: configuration)
    }

    func service(_ store: (any CellularRestorationStore)? = nil) -> Choreography {
        .init(store: store ?? journal, shortcuts: self, observe: { [self] work in
            onRead?()
            return .init(work: returnedWork ?? work, route: route, generation: generation, state: state,
                         origin: origin, configuration: configuration, shortcuts: available,
                         deviceReady: ready, authorized: authorized)
        }, clock: clock, sleep: { [self] interval in await record(interval) })
    }

    private func record(_ interval: UInt64) { pauses.append(interval) }

    func launch(_ name: M14ShortcutName, deadline: MonotonicDeadline,
                authorized: @escaping @MainActor @Sendable () -> Bool) async -> CellularShortcutLaunch {
        beforeLaunch?()
        guard authorized(), !Task.isCancelled, !deadline.isExpired(at: clock.now()) else { return .notSubmitted }
        let disabling = name.value == "TurnOffData"
        let reply = disabling ? off : on
        if reply != .notSubmitted {
            calls.append(name.value)
            if disabling ? changeOff : changeOn {
                state = disabling ? .disabled : .enabled
                origin = .shortcut(job.work.identity)
            }
        }
        if disabling { try? afterOff?() }
        if !disabling { await afterOn?() }
        return reply
    }
}
