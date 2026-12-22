import Foundation
import XCTest
@testable import ByStore
@testable import ByStoreDomain

final class BSTAPP0006Tests: XCTestCase {
    func testOnboardingAndLastGoodWritesDoNotSetTheFirstLaunchMarker() async throws {
        let fixture = try Fixture()
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let target = try fixture.snapshot(fixture.accountScope(), revision: 3)
        await fixture.configuration.seed(target)
        let installation = try await fixture.configuration.snapshot(fixture.installationScope)

        let saved = try await lifecycle.recordLastGoodScope(
            target.scope,
            expectedTargetSnapshotID: target.id,
            expectedInstallationSnapshotID: installation.id
        )
        XCTAssertNil(saved.launchState.firstLaunch)
        let completed = try await lifecycle.completeOnboarding(expectedSnapshotID: saved.configurationSnapshotID)
        XCTAssertNil(completed.launchState.firstLaunch)
        XCTAssertTrue(completed.launchState.hasCompletedOnboarding)
        XCTAssertEqual(completed.launchState.lastGoodScope?.snapshotID, target.id)
    }

    func testBootstrapInitializesAbsentMarkerWithoutResettingExistingMetadata() async throws {
        let fixture = try Fixture()
        let target = try fixture.snapshot(fixture.accountScope(), revision: 3)
        let reference = try M01LastGoodScope(settingScope: target.scope, schemaVersion: target.schemaVersion, revision: target.revision)
        let previous = try M01LaunchState(firstLaunch: nil, hasCompletedOnboarding: true, lastGoodScope: reference)
        await fixture.configuration.seed(target)
        await fixture.configuration.seed(try fixture.snapshot(fixture.installationScope, revision: 2, state: previous))
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))

        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        XCTAssertEqual(boot.launchState.firstLaunch, fixture.date)
        XCTAssertTrue(boot.launchState.hasCompletedOnboarding)
        XCTAssertEqual(boot.launchState.lastGoodScope, reference)
        XCTAssertEqual(boot.configurationSnapshotID.revision.rawValue, 3)
    }

    func testBootstrapInitializesDurableOnboardingAndDoesNotConvertItIntoReadiness() async throws {
        let fixture = try Fixture()
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))

        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        XCTAssertEqual(boot.launchState.firstLaunch, fixture.date)
        XCTAssertFalse(boot.launchState.hasCompletedOnboarding)
        XCTAssertEqual(boot.configurationSnapshotID.revision.rawValue, 1)
        XCTAssertEqual(boot.onboardingSteps, OnboardingStep.allCases)
        XCTAssertEqual(boot.recovery, .complete)
        XCTAssertEqual(boot.restoration, .none)
        XCTAssertTrue(boot.launchState.lastGoodScope == nil)

        let completion = try await lifecycle.completeOnboarding(expectedSnapshotID: boot.configurationSnapshotID)
        XCTAssertTrue(completion.launchState.hasCompletedOnboarding)
        XCTAssertEqual(completion.configurationSnapshotID.revision.rawValue, 2)
        let resumed = try await lifecycle.bootstrap(LaunchInput(sceneReason: .sceneConnection))
        XCTAssertEqual(resumed.onboardingSteps, [])
        XCTAssertTrue(resumed.launchState.hasCompletedOnboarding)
        XCTAssertEqual(resumed.configurationSnapshotID.revision.rawValue, 2)
    }

    func testLastGoodReferenceIsExactScopedRevisionAndBecomesStaleWithoutBeingCleared() async throws {
        let fixture = try Fixture()
        let targetScope = try fixture.accountScope()
        let target = try fixture.snapshot(targetScope, revision: 3)
        await fixture.configuration.seed(target)
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))

        let stored = try await lifecycle.recordLastGoodScope(
            targetScope,
            expectedTargetSnapshotID: target.id,
            expectedInstallationSnapshotID: boot.configurationSnapshotID
        )
        XCTAssertEqual(stored.launchState.lastGoodScope?.snapshotID, target.id)

        let restored = try await lifecycle.bootstrap(LaunchInput(sceneReason: .sceneConnection))
        XCTAssertEqual(restored.restoration, .available(target.id))

        let advanced = try fixture.snapshot(targetScope, revision: 4)
        await fixture.configuration.seed(advanced)
        let stale = try await lifecycle.bootstrap(LaunchInput(sceneReason: .sceneConnection))
        XCTAssertEqual(stale.restoration, .stale)
        XCTAssertEqual(stale.launchState.lastGoodScope?.snapshotID, target.id)
    }

    func testTargetRevisionChangingDuringFinalGlobalReadIsRevalidatedBeforeAvailabilityProjection() async throws {
        let fixture = try Fixture()
        let targetScope = try fixture.accountScope()
        let target = try fixture.snapshot(targetScope, revision: 3)
        await fixture.configuration.seed(target)
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        let saved = try await lifecycle.recordLastGoodScope(
            targetScope,
            expectedTargetSnapshotID: target.id,
            expectedInstallationSnapshotID: boot.configurationSnapshotID
        )

        // A resumed read performs: installation snapshot, post-recovery installation snapshot,
        // target snapshot, then a final installation snapshot. Advance the target while that
        // last read is suspended; the lifecycle must validate the target once more afterward.
        let gate = SnapshotReadGate()
        let readsBeforeResume = await fixture.configuration.snapshotReadCount()
        await fixture.configuration.holdSnapshotRead(ordinal: readsBeforeResume + 4, at: gate)
        let resumed = Task { try await lifecycle.bootstrap(LaunchInput(sceneReason: .sceneConnection)) }
        await gate.waitUntilEntered()
        let advanced = try fixture.snapshot(targetScope, revision: 4)
        await fixture.configuration.seed(advanced)
        await gate.release()

        let snapshot = try await resumed.value
        XCTAssertEqual(snapshot.restoration, .stale)
        XCTAssertEqual(snapshot.launchState.lastGoodScope?.snapshotID, target.id)
        XCTAssertEqual(saved.launchState.lastGoodScope?.snapshotID, target.id)
    }

    func testGlobalRevisionChangingDuringFinalScopeValidationRejectsMixedProjection() async throws {
        let fixture = try Fixture()
        let targetScope = try fixture.accountScope()
        let target = try fixture.snapshot(targetScope, revision: 3)
        await fixture.configuration.seed(target)
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        let saved = try await lifecycle.recordLastGoodScope(
            targetScope,
            expectedTargetSnapshotID: target.id,
            expectedInstallationSnapshotID: boot.configurationSnapshotID
        )

        // Resume reads global, global, target, global, target. Mutate the installation snapshot
        // while the final target validation is suspended. The lifecycle must not return the old
        // launch metadata with a restoration result observed after that metadata was replaced.
        let gate = SnapshotReadGate()
        let readsBeforeResume = await fixture.configuration.snapshotReadCount()
        await fixture.configuration.holdSnapshotRead(ordinal: readsBeforeResume + 5, at: gate)
        let resumed = Task { try await lifecycle.resume() }
        await gate.waitUntilEntered()

        let changedState = try M01LaunchState(
            firstLaunch: saved.launchState.firstLaunch,
            hasCompletedOnboarding: true,
            lastGoodScope: saved.launchState.lastGoodScope
        )
        let changedGlobal = try fixture.snapshot(
            fixture.installationScope,
            revision: saved.configurationSnapshotID.revision.rawValue + 1,
            state: changedState
        )
        await fixture.configuration.seed(changedGlobal)
        await gate.release()

        do {
            let projection = try await resumed.value
            XCTFail("Expected stale-generation rejection, got projection at revision \(projection.configurationSnapshotID.revision.rawValue).")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let current = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertEqual(current, changedGlobal, "The in-flight read must not mutate committed lifecycle metadata.")
        XCTAssertEqual(current.applicationLaunchState, changedState)
        XCTAssertEqual(current.revision.rawValue, saved.configurationSnapshotID.revision.rawValue + 1)

        let coherent = try await lifecycle.resume()
        XCTAssertEqual(coherent.configurationSnapshotID, changedGlobal.id)
        XCTAssertEqual(coherent.launchState, changedState)
        XCTAssertEqual(coherent.restoration, .available(target.id))
    }

    func testCancellationDuringFinalScopeValidationDoesNotPublishProjection() async throws {
        let fixture = try Fixture()
        let targetScope = try fixture.accountScope()
        let target = try fixture.snapshot(targetScope, revision: 3)
        await fixture.configuration.seed(target)
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        let saved = try await lifecycle.recordLastGoodScope(
            targetScope,
            expectedTargetSnapshotID: target.id,
            expectedInstallationSnapshotID: boot.configurationSnapshotID
        )

        let gate = SnapshotReadGate()
        let readsBeforeResume = await fixture.configuration.snapshotReadCount()
        await fixture.configuration.holdSnapshotRead(ordinal: readsBeforeResume + 5, at: gate)
        let resumed = Task { try await lifecycle.resume() }
        await gate.waitUntilEntered()
        resumed.cancel()
        await gate.release()

        do {
            _ = try await resumed.value
            XCTFail("A cancelled final scope validation must not publish a lifecycle projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let current = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertEqual(current.id, saved.configurationSnapshotID)
        XCTAssertEqual(current.applicationLaunchState, saved.launchState)
    }

    func testNewerResumeSupersedesProjectionSuspendedDuringFinalScopeValidation() async throws {
        let fixture = try Fixture()
        let targetScope = try fixture.accountScope()
        let target = try fixture.snapshot(targetScope, revision: 3)
        await fixture.configuration.seed(target)
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        let saved = try await lifecycle.recordLastGoodScope(
            targetScope,
            expectedTargetSnapshotID: target.id,
            expectedInstallationSnapshotID: boot.configurationSnapshotID
        )

        let gate = SnapshotReadGate()
        let readsBeforeResume = await fixture.configuration.snapshotReadCount()
        await fixture.configuration.holdSnapshotRead(ordinal: readsBeforeResume + 5, at: gate)
        let older = Task { try await lifecycle.resume() }
        await gate.waitUntilEntered()

        let newer = try await lifecycle.resume()
        XCTAssertEqual(newer.configurationSnapshotID, saved.configurationSnapshotID)
        XCTAssertEqual(newer.restoration, .available(target.id))
        await gate.release()

        do {
            _ = try await older.value
            XCTFail("A superseded read must not publish after suspension at the final scope validation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let current = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertEqual(current.id, saved.configurationSnapshotID)
        XCTAssertEqual(current.applicationLaunchState, saved.launchState)
    }

    func testStaleExpectedRevisionDoesNotCompleteOnboarding() async throws {
        let fixture = try Fixture()
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        let advanced = try fixture.snapshot(fixture.installationScope, revision: 2, state: boot.launchState)
        await fixture.configuration.seed(advanced)

        do {
            _ = try await lifecycle.completeOnboarding(expectedSnapshotID: boot.configurationSnapshotID)
            XCTFail("A stale launch snapshot must not overwrite a concurrent configuration revision.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let unchanged = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertEqual(unchanged, advanced)
        XCTAssertFalse(unchanged.applicationLaunchState?.hasCompletedOnboarding ?? true)
    }

    func testLastGoodScopeCannotCrossInstallationOrPointToGlobalScope() async throws {
        let fixture = try Fixture()
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        let foreignScope = try SettingScope(installationID: InstallationID(testUUID(88)), accountID: AccountID(testUUID(89)))
        let foreignSnapshot = try fixture.snapshot(foreignScope, revision: 1)
        await fixture.configuration.seed(foreignSnapshot)
        do {
            _ = try await lifecycle.recordLastGoodScope(
                foreignScope,
                expectedTargetSnapshotID: foreignSnapshot.id,
                expectedInstallationSnapshotID: boot.configurationSnapshotID
            )
            XCTFail("A scope from another installation must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        do {
            _ = try M01LastGoodScope(
                settingScope: fixture.installationScope,
                schemaVersion: 1,
                revision: ConfigurationRevision(rawValue: 1)
            )
            XCTFail("The installation-global snapshot cannot point to its own revision as last-good.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let unchanged = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertEqual(unchanged.id, boot.configurationSnapshotID)
    }

    func testRecoveryDoesNotPublishAReportReturnedAfterItsDeadline() async throws {
        let fixture = try Fixture()
        let clock = AdjustableLifecycleClock()
        let recovery = RecoveryGate(report: try fixture.report())
        let lifecycle = try fixture.lifecycle(recovery: recovery, clock: clock)
        let boot = Task { try await lifecycle.resume() }
        await recovery.waitUntilEntered()
        clock.set(30_000_000_010)
        await recovery.release()

        let result = try await boot.value
        XCTAssertEqual(result.recovery, .unavailable(.deadlineExceeded))
        XCTAssertTrue(result.recoveryReport.isPendingRecovery)
        XCTAssertNotNil(result.launchState.firstLaunch)
    }

    func testSavedScopeIsObservedBeforeRecoveryBegins() async throws {
        let fixture = try Fixture()
        let target = try fixture.snapshot(fixture.accountScope(), revision: 3)
        let reference = try M01LastGoodScope(settingScope: target.scope, schemaVersion: 1, revision: target.revision)
        let state = try M01LaunchState(firstLaunch: fixture.date, hasCompletedOnboarding: true, lastGoodScope: reference)
        await fixture.configuration.seed(try fixture.snapshot(fixture.installationScope, revision: 4, state: state))
        await fixture.configuration.seed(target)
        let recovery = RecoveryGate(report: try fixture.report())
        let lifecycle = try fixture.lifecycle(recovery: recovery)
        let boot = Task { try await lifecycle.resume() }
        await recovery.waitUntilEntered()
        let readsBeforeRecovery = await fixture.configuration.snapshotReadCount()
        await recovery.release()

        XCTAssertGreaterThanOrEqual(readsBeforeRecovery, 2)
        let result = try await boot.value
        XCTAssertEqual(result.restoration, .available(target.id))
        XCTAssertEqual(result.launchState, state)
    }

    func testRecoveryPendingIsReportedSeparatelyFromOnboardingCompletion() async throws {
        let fixture = try Fixture()
        let pendingReport = try fixture.report(coverage: .incomplete(.unavailable))
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: pendingReport))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        XCTAssertEqual(boot.recovery, .pending)
        XCTAssertFalse(boot.launchState.hasCompletedOnboarding)

        let completion = try await lifecycle.completeOnboarding(expectedSnapshotID: boot.configurationSnapshotID)
        XCTAssertTrue(completion.launchState.hasCompletedOnboarding)
        let afterCompletion = try await lifecycle.bootstrap(LaunchInput(sceneReason: .sceneConnection))
        XCTAssertEqual(afterCompletion.recovery, .pending)
        XCTAssertTrue(afterCompletion.launchState.hasCompletedOnboarding)
    }

    func testUnavailableRecoveryAndRestorationRemainTyped() async throws {
        let fixture = try Fixture()
        let unavailable = try fixture.lifecycle(recovery: FailingRecovery(failure: fixture.failure(.unavailable)))
        let unavailableBoot = try await unavailable.bootstrap(LaunchInput(sceneReason: .processStart))
        XCTAssertEqual(unavailableBoot.recovery, .unavailable(.unavailable))
        XCTAssertEqual(unavailableBoot.restoration, .unavailable(.unavailable))

        let target = try fixture.accountScope()
        let targetSnapshot = try fixture.snapshot(target, revision: 1)
        await fixture.configuration.seed(targetSnapshot)
        let global = try await fixture.configuration.snapshot(fixture.installationScope)
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let saved = try await lifecycle.recordLastGoodScope(
            target,
            expectedTargetSnapshotID: targetSnapshot.id,
            expectedInstallationSnapshotID: global.id
        )
        await fixture.configuration.failReads(for: target)
        let restored = try await lifecycle.bootstrap(LaunchInput(sceneReason: .sceneConnection))
        XCTAssertEqual(restored.restoration, .unavailable(.unavailable))
        XCTAssertEqual(restored.launchState.lastGoodScope?.snapshotID, targetSnapshot.id)
        XCTAssertEqual(saved.launchState.lastGoodScope?.snapshotID, targetSnapshot.id)
    }

    func testStoreInitializationFailurePreventsRecoveryAndLifecycleMutation() async throws {
        let fixture = try Fixture()
        await fixture.configuration.failReads(for: fixture.installationScope)
        let recovery = CountingRecovery(report: try fixture.report())
        let lifecycle = try fixture.lifecycle(recovery: recovery)

        do {
            _ = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
            XCTFail("A failed M02 snapshot read must stop startup before recovery or lifecycle writes.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        let recoveryCalls = await recovery.callCount()
        XCTAssertEqual(recoveryCalls, 0)
        let stored = await fixture.configuration.storedSnapshot(for: fixture.installationScope)
        XCTAssertNil(stored?.applicationLaunchState)
    }

    func testCancelledTypedRecoveryFailureSnapshotReadDoesNotPublishProjection() async throws {
        try await assertCancelledRecoveryFailureRead(
            recovery: { FailingRecovery(failure: $0.failure(.unavailable)) }
        )
    }

    func testCancelledGenericRecoveryFailureSnapshotReadDoesNotPublishProjection() async throws {
        try await assertCancelledRecoveryFailureRead(
            recovery: { _ in GenericFailingRecovery() }
        )
    }

    func testNewerBootstrapOwnsProjectionWhenRecoveryCompletesOutOfOrder() async throws {
        let fixture = try Fixture()
        let recovery = SequencedRecovery()
        let lifecycle = try fixture.lifecycle(recovery: recovery)

        let earlier = Task { try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart)) }
        await recovery.waitUntilEntered(1)
        let later = Task { try await lifecycle.bootstrap(LaunchInput(sceneReason: .sceneConnection)) }
        await recovery.waitUntilEntered(2)

        await recovery.release(2, report: try fixture.report())
        let latest = try await later.value
        XCTAssertEqual(latest.launchReason, .sceneConnection)

        await recovery.release(1, report: try fixture.report())
        do {
            _ = try await earlier.value
            XCTFail("A superseded recovery result must not publish a lifecycle projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testResumeSupersedesBootstrapWithoutPublishingItsLateRecoveryResult() async throws {
        let fixture = try Fixture()
        let recovery = SequencedRecovery()
        let lifecycle = try fixture.lifecycle(recovery: recovery)

        let earlier = Task { try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart)) }
        await recovery.waitUntilEntered(1)
        let resumed = Task { try await lifecycle.resume() }
        await recovery.waitUntilEntered(2)

        await recovery.release(2, report: try fixture.report())
        let resumedSnapshot = try await resumed.value
        XCTAssertEqual(resumedSnapshot.launchReason, .sceneConnection)

        await recovery.release(1, report: try fixture.report())
        do {
            _ = try await earlier.value
            XCTFail("A late bootstrap result must not publish after resume took ownership.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testOlderResumeCannotPublishAfterNewerResume() async throws {
        let fixture = try Fixture()
        let recovery = SequencedRecovery()
        let lifecycle = try fixture.lifecycle(recovery: recovery)

        let earlier = Task { try await lifecycle.resume() }
        await recovery.waitUntilEntered(1)
        let later = Task { try await lifecycle.resume() }
        await recovery.waitUntilEntered(2)

        await recovery.release(2, report: try fixture.report())
        let latest = try await later.value
        XCTAssertEqual(latest.launchReason, .sceneConnection)

        await recovery.release(1, report: try fixture.report())
        do {
            _ = try await earlier.value
            XCTFail("A superseded resume result must not publish.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testOnboardingMutationDuringRecoveryMakesInFlightProjectionStale() async throws {
        let fixture = try Fixture()
        let recovery = RecoveryGate(report: try fixture.report())
        let lifecycle = try fixture.lifecycle(recovery: recovery)
        let boot = Task { try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart)) }
        await recovery.waitUntilEntered()

        let current = try await fixture.configuration.snapshot(fixture.installationScope)
        let committed = try await lifecycle.completeOnboarding(expectedSnapshotID: current.id)
        XCTAssertTrue(committed.launchState.hasCompletedOnboarding)
        await recovery.release()

        do {
            _ = try await boot.value
            XCTFail("The bootstrap must not publish state read before an overlapping lifecycle mutation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let persisted = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertTrue(persisted.applicationLaunchState?.hasCompletedOnboarding ?? false)
        XCTAssertEqual(persisted.revision.rawValue, committed.configurationSnapshotID.revision.rawValue)
    }

    func testInstallationSnapshotIdentityIsRequiredBeforeRecoveryOrMutation() async throws {
        let fixture = try Fixture()
        let foreignScope = try SettingScope(installationID: InstallationID(testUUID(77)))
        let foreignSnapshot = try fixture.snapshot(foreignScope, revision: 1)
        await fixture.configuration.returnSnapshot(foreignSnapshot, for: fixture.installationScope)
        let recovery = CountingRecovery(report: try fixture.report())
        let lifecycle = try fixture.lifecycle(recovery: recovery)

        do {
            _ = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
            XCTFail("A matching ID argument cannot substitute for a snapshot bound to that installation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let recoveryCalls = await recovery.callCount()
        let stored = await fixture.configuration.storedSnapshot(for: fixture.installationScope)
        XCTAssertEqual(recoveryCalls, 0)
        XCTAssertNil(stored)
    }

    func testCancellationAfterRecoveryReadDoesNotPublishProjectionOrUndoCommittedInitialState() async throws {
        let fixture = try Fixture()
        let gate = RecoveryGate(report: try fixture.report())
        let lifecycle = try fixture.lifecycle(recovery: gate)
        let task = Task { try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart)) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("A cancelled startup must not publish a lifecycle projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let persisted = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertEqual(persisted.id.revision.rawValue, 1)
        XCTAssertEqual(persisted.applicationLaunchState?.hasCompletedOnboarding, false)
    }

    func testSceneTransitionsAreEphemeralAndLifecycleDiagnosticsAreRedacted() async throws {
        let fixture = try Fixture()
        let lifecycle = try fixture.lifecycle(recovery: FixedRecovery(report: try fixture.report()))
        let boot = try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart))
        await lifecycle.transition(.background)
        let background = try await lifecycle.resume()
        XCTAssertEqual(background.scenePhase, .background)
        XCTAssertEqual(background.configurationSnapshotID, boot.configurationSnapshotID)

        let sentinel = fixture.installationID.rawValue.uuidString
        for representation in [
            String(describing: lifecycle), String(reflecting: lifecycle),
            String(describing: boot), String(reflecting: boot),
            String(describing: boot.launchState), String(reflecting: boot.launchState)
        ] {
            XCTAssertFalse(representation.contains(sentinel))
        }
    }

    private func assertCancelledRecoveryFailureRead(
        recovery makeRecovery: (Fixture) -> any ResourceRecoveryCoordinatorPort
    ) async throws {
        let fixture = try Fixture()
        let gate = SnapshotReadGate()
        await fixture.configuration.holdSnapshotRead(ordinal: 3, at: gate)
        let lifecycle = try fixture.lifecycle(recovery: makeRecovery(fixture))
        let task = Task { try await lifecycle.bootstrap(LaunchInput(sceneReason: .processStart)) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("Cancellation after the final snapshot suspension must not return a normal projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let committed = try await fixture.configuration.snapshot(fixture.installationScope)
        XCTAssertEqual(committed.revision.rawValue, 1, "The pre-recovery M02 commit remains durable.")
        XCTAssertEqual(committed.applicationLaunchState?.hasCompletedOnboarding, false)
    }
}

private struct Fixture {
    let installationID = InstallationID(testUUID(1))
    let installationScope: SettingScope
    let configuration: LifecycleConfigurationFake
    let date = Date(timeIntervalSince1970: 1_800_000_100)
    let ids = UUIDSequence()

    init() throws {
        installationScope = try SettingScope(installationID: installationID)
        configuration = LifecycleConfigurationFake()
    }

    func accountScope() throws -> SettingScope {
        try SettingScope(installationID: installationID, accountID: AccountID(testUUID(2)))
    }

    func snapshot(
        _ scope: SettingScope,
        revision: UInt64,
        state: M01LaunchState? = nil
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: 1,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: scope,
            settings: [],
            applicationLaunchState: state
        )
    }

    func lifecycle(recovery: any ResourceRecoveryCoordinatorPort,
                   clock: any MonotonicClock = LifecycleClock()) throws -> AppShellLifecycle {
        try AppShellLifecycle(
            installationID: installationID,
            configuration: configuration,
            launchStatePersistence: configuration,
            launchVault: EmptyLifecycleVault(),
            recoveryCoordinator: recovery,
            clock: clock,
            now: { date },
            makeOperationID: { ids.next() }
        )
    }

    func report(
        coverage: ResourceRecoveryReport.Coverage = .allRegisteredPartitions,
        installationID: InstallationID? = nil
    ) throws -> ResourceRecoveryReport {
        try ResourceRecoveryReport(
            installationID: installationID ?? self.installationID,
            coverage: coverage,
            findings: [],
            omittedFindingCount: 0
        )
    }

    func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: code,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ))
    }

}

private struct EmptyLifecycleVault: LaunchVaultObservationPort {
    func observeLaunchVault(_ request: LaunchVaultRequest) async throws -> LaunchVaultObservation {
        try LaunchVaultObservation(request: request, presence: .empty, observedAt: request.requestedAt)
    }
}

private actor LifecycleConfigurationFake: ConfigurationPort, M01LaunchStatePersistencePort {
    private var snapshots: [SettingScope: ConfigSnapshot] = [:]
    private var failingReads: Set<SettingScope> = []
    private var snapshotReadCountValue = 0
    private var heldSnapshotRead: (ordinal: Int, gate: SnapshotReadGate)?
    private var returnedSnapshots: [SettingScope: ConfigSnapshot] = [:]

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        snapshotReadCountValue += 1
        let ordinal = snapshotReadCountValue
        if let heldSnapshotRead, heldSnapshotRead.ordinal == ordinal {
            await heldSnapshotRead.gate.suspend()
            self.heldSnapshotRead = nil
        }
        if failingReads.contains(scope) { throw lifecycleFailure(.unavailable, scope: scope.identity) }
        if let snapshot = returnedSnapshots[scope] { return snapshot }
        if let snapshot = snapshots[scope] { return snapshot }
        return try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 0)),
            scope: scope,
            settings: []
        )
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        throw lifecycleFailure(.unavailable, scope: draft.scope.identity)
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        throw lifecycleFailure(.unavailable, scope: plan.scope.identity)
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw lifecycleFailure(.unavailable, scope: scope.identity)
    }

    func persistApplicationLaunchState(
        _ state: M01LaunchState,
        installationScope: SettingScope,
        expectedSnapshotID: ConfigSnapshotID,
        context: FrozenContext
    ) async throws -> ConfigSnapshot {
        guard installationScope.kind == .global,
              context.scope == installationScope.identity,
              context.configurationRevision == expectedSnapshotID.revision,
              expectedSnapshotID.scope == installationScope.identity,
              state.lastGoodScope == nil
                || state.lastGoodScope?.settingScope.identity.installationID == installationScope.identity.installationID else {
            throw lifecycleFailure(.invalidInput, scope: installationScope.identity)
        }
        let current = try await snapshot(installationScope)
        guard current.id == expectedSnapshotID else {
            throw lifecycleFailure(.staleGeneration, scope: installationScope.identity)
        }
        let nextID = try current.revision.successor()
        let committed = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: current.scope.identity, schemaVersion: current.schemaVersion, revision: nextID),
            scope: current.scope,
            settings: current.settings,
            compatibilityEntries: current.compatibilityEntries,
            applicationLaunchState: state,
            providerRegistry: current.providerRegistry
        )
        snapshots[installationScope] = committed
        return committed
    }

    func seed(_ snapshot: ConfigSnapshot) {
        snapshots[snapshot.scope] = snapshot
    }

    func failReads(for scope: SettingScope) {
        failingReads.insert(scope)
    }

    func holdSnapshotRead(ordinal: Int, at gate: SnapshotReadGate) {
        heldSnapshotRead = (ordinal, gate)
    }

    func returnSnapshot(_ snapshot: ConfigSnapshot, for requestedScope: SettingScope) {
        returnedSnapshots[requestedScope] = snapshot
    }

    func storedSnapshot(for scope: SettingScope) -> ConfigSnapshot? {
        snapshots[scope]
    }

    func snapshotReadCount() -> Int { snapshotReadCountValue }
}

private actor FixedRecovery: ResourceRecoveryCoordinatorPort {
    private let report: ResourceRecoveryReport
    init(report: ResourceRecoveryReport) { self.report = report }
    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport { report }
}

private actor FailingRecovery: ResourceRecoveryCoordinatorPort {
    private let failure: Failure
    init(failure: Failure) { self.failure = failure }
    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport { throw failure }
}

private actor GenericFailingRecovery: ResourceRecoveryCoordinatorPort {
    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        throw GenericRecoveryError.failed
    }
}

private enum GenericRecoveryError: Error {
    case failed
}

private actor CountingRecovery: ResourceRecoveryCoordinatorPort {
    private let report: ResourceRecoveryReport
    private var calls = 0

    init(report: ResourceRecoveryReport) { self.report = report }
    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        calls += 1
        return report
    }
    func callCount() -> Int { calls }
}

private actor RecoveryGate: ResourceRecoveryCoordinatorPort {
    private let report: ResourceRecoveryReport
    private var continuation: CheckedContinuation<ResourceRecoveryReport, any Error>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?

    init(report: ResourceRecoveryReport) { self.report = report }

    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            enteredContinuation?.resume()
            enteredContinuation = nil
        }
    }

    func waitUntilEntered() async {
        if continuation != nil { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func release() {
        continuation?.resume(returning: report)
        continuation = nil
    }
}

private actor SequencedRecovery: ResourceRecoveryCoordinatorPort {
    private var nextOrdinal = 0
    private var pending: [Int: CheckedContinuation<ResourceRecoveryReport, any Error>] = [:]
    private var entryWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        nextOrdinal += 1
        let ordinal = nextOrdinal
        return try await withCheckedThrowingContinuation { continuation in
            pending[ordinal] = continuation
            entryWaiters.removeValue(forKey: ordinal)?.resume()
        }
    }

    func waitUntilEntered(_ ordinal: Int) async {
        if pending[ordinal] != nil { return }
        await withCheckedContinuation { entryWaiters[ordinal] = $0 }
    }

    func release(_ ordinal: Int, report: ResourceRecoveryReport) {
        pending.removeValue(forKey: ordinal)?.resume(returning: report)
    }
}

private actor SnapshotReadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?

    func suspend() async {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private final class UUIDSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var ordinal: UInt8 = 20

    func next() -> UUID {
        lock.lock()
        defer { lock.unlock() }
        ordinal &+= 1
        return UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, ordinal))
    }
}

private struct LifecycleClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 10) }
}

private final class AdjustableLifecycleClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var uptime: UInt64 = 10

    func set(_ value: UInt64) { lock.withLock { uptime = value } }
    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: uptime) } }
}

private func lifecycleFailure(_ code: FailureCode, scope: Scope) -> Failure {
    Failure(classification: FailureClassification(
        domain: .application,
        code: code,
        phase: .observing,
        retry: .safeRead,
        effectCertainty: .unavailable,
        recoveryAction: .retrySafeRead
    ), scope: scope)
}

private func testUUID(_ ordinal: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, ordinal))
}
