import Foundation
import XCTest
import ByStoreDomain
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import ByStore

@MainActor
final class BSTAPP0025Tests: XCTestCase {
    func testReadsCurrentAndPreviousGenerationsAndPreservesLastGoodOnStorageFailure() async throws {
        let f = try BackupFixture()
        let current = try f.manifest(f.plan(.manual, ordinal: 2), complete: false)
        let previous = try f.manifest(f.plan(.manual, ordinal: 3))
        await f.owner.setGenerations(current: current, previous: previous, lastGood: previous.id)
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        XCTAssertEqual(model.generations?.current, current)
        XCTAssertEqual(model.generations?.previous, previous)
        XCTAssertEqual(model.generations?.lastGood, previous.id)
        XCTAssertEqual(model.generations?.current?.skippedEntries.map(\.reason), [.permissionDenied])
        XCTAssertEqual(model.generations?.current?.exclusions.map(\.reason), [.ownerPolicy])
        XCTAssertFalse(model.canPrepare(.deactivate))
        XCTAssertFalse(model.canPrepare(.restore, generation: .current))
        XCTAssertTrue(model.canPrepare(.restore, generation: .previous))

        await f.owner.failCatalog()
        await model.refresh()?.value
        XCTAssertEqual(model.issue, .storage)
        XCTAssertEqual(model.generations?.lastGood, previous.id)
        XCTAssertFalse(model.hasCurrentGenerations)
        XCTAssertNil(model.prepare(.restore, generation: .previous))
    }

    func testRejectsForeignAppAndDeviceManifestsEvenWithMatchingRecordID() async throws {
        let f = try BackupFixture()
        for foreign in [try BackupFixture(bundle: "com.example.other-slot"),
                        try BackupFixture(deviceOrdinal: 20), try BackupFixture(installationOrdinal: 20)] {
            let manifest = try foreign.manifest(foreign.plan(.manual, ordinal: 2))
            await f.owner.setGenerations(current: manifest, lastGood: manifest.id)
            let model = f.model()
            await model.appear(scene: f.sceneSource)?.value
            XCTAssertEqual(model.issue, .stale)
            XCTAssertNil(model.generations)
            XCTAssertNil(model.prepare(.manual))
        }
        let count = await f.owner.submissions
        XCTAssertTrue(count.isEmpty)
    }

    func testRejectsDuplicateGenerationsAndFalseLastGood() async throws {
        let f = try BackupFixture()
        let incomplete = try f.manifest(f.plan(.manual, ordinal: 2), complete: false)
        for previous in [nil, incomplete] {
            await f.owner.setGenerations(current: incomplete, previous: previous, lastGood: incomplete.id)
            let model = f.model()
            await model.appear(scene: f.sceneSource)?.value
            XCTAssertEqual(model.issue, .invalid)
            XCTAssertNil(model.generations)
        }
    }

    func testBackupWaitsForCommittedOwnerResultAndIndependentManifestReadback() async throws {
        let f = try BackupFixture()
        let model = try await f.prepare(.manual)
        let plan = try XCTUnwrap(model.review)
        let manifest = try f.manifest(plan)
        try await f.owner.setSnapshot(f.snapshot(plan, state: .running))
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .running)
        XCTAssertNil(model.reportedManifest)
        XCTAssertNil(model.submit(plan))
        XCTAssertNil(model.prepare(.manual))

        try await f.owner.setSnapshot(f.snapshot(plan, state: .succeeded))
        await model.inspectOperation()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertNotEqual(model.outcome, .confirmed(.manual))

        try await f.owner.setSnapshot(f.snapshot(plan, state: .succeeded, revision: 11))
        try await f.owner.setResult(f.result(plan, manifest: manifest))
        await model.inspectOperation()?.value
        XCTAssertEqual(model.issue, .storage)
        XCTAssertNotEqual(model.outcome, .confirmed(.manual))

        await f.owner.store(manifest)
        await model.inspectOperation()?.value
        XCTAssertEqual(model.outcome, .confirmed(.manual))
        XCTAssertEqual(model.reportedManifest, manifest)
        let submitted = await f.owner.submissions
        XCTAssertEqual(submitted, [plan])
    }

    func testForeignManifestCannotConfirmAnOtherwiseMatchingOwnerResult() async throws {
        let f = try BackupFixture()
        let model = try await f.prepare(.manual)
        let plan = try XCTUnwrap(model.review)
        let foreign = try BackupFixture(deviceOrdinal: 12)
        let foreignPlan = try foreign.plan(.manual, ordinal: 1)
        XCTAssertEqual(foreignPlan.operation, plan.operation)
        XCTAssertEqual(foreignPlan.reservedBackupRecordID, plan.reservedBackupRecordID)
        let manifest = try foreign.manifest(foreignPlan)
        await f.owner.store(manifest)
        try await f.owner.setResult(foreign.result(foreignPlan, manifest: manifest))
        try await f.owner.setSnapshot(f.snapshot(plan, state: .succeeded))
        await model.submit(plan)?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertEqual(model.outcome, .recoveryRequired)
        XCTAssertNil(model.reportedManifest)
    }

    func testRestorePreviousUsesExactGenerationAndNeverReplacesCurrentFirst() async throws {
        let f = try BackupFixture()
        let current = try f.manifest(f.plan(.manual, ordinal: 2))
        let previous = try f.manifest(f.plan(.manual, ordinal: 3))
        await f.owner.setGenerations(current: current, previous: previous, lastGood: current.id)
        let model = try await f.prepare(.restore, generation: .previous)
        let plan = try XCTUnwrap(model.review)
        XCTAssertEqual(plan.request.sourceManifest, previous)
        XCTAssertEqual(plan.lastGoodBackup, current)
        XCTAssertTrue(BackupDecisionDisclosure.appData(.restore, .previous).isDestructive)
        XCTAssertTrue(BackupDecisionDisclosure.appData(.restore, .previous).details.contains {
            $0.contains("retain the current generation")
        })
        try await f.finish(plan)
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .confirmed(.restore))
        let ids = try await f.owner.catalog(f.target.record)
        XCTAssertEqual(ids.current, current.id)
        XCTAssertEqual(ids.previous, previous.id)
        let submitted = await f.owner.submissions
        XCTAssertEqual(submitted.first?.request.sourceManifest?.id, previous.id)
    }

    func testIncompleteDeactivationPreservesLastGoodAndStartsNoFurtherOperation() async throws {
        let f = try BackupFixture()
        let good = try f.manifest(f.plan(.manual, ordinal: 2))
        await f.owner.setGenerations(current: good, lastGood: good.id)
        let model = try await f.prepare(.deactivate)
        let plan = try XCTUnwrap(model.review)
        let incomplete = try f.manifest(plan, complete: false)
        let snapshot = try f.snapshot(plan, state: .recoveryRequired, certainty: .partial)
        let recovery = try f.recovery(snapshot)
        await f.owner.setSnapshot(snapshot)
        await f.owner.setRecovery(recovery)
        try await f.owner.setResult(BackupOperationResult(plan: plan, disposition: .incomplete,
            state: .recoveryRequired, effectCertainty: .partial, manifest: incomplete, recoveryPlan: recovery))
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .incomplete)
        XCTAssertEqual(model.target?.record.activity, .active)
        XCTAssertEqual(model.submittedPlan?.lastGoodBackup, good)
        XCTAssertEqual(model.submittedPlan?.originalPayload, plan.originalPayload)
        XCTAssertNil(model.prepare(.deactivate))
        XCTAssertNil(model.submit(plan))
        await model.reviewOriginalAppRecovery()?.value
        XCTAssertEqual(model.originalAppRecovery, .reconcileEffects)
        let observed = await f.owner.reconciliations
        XCTAssertEqual(observed, [plan.operation.operationID])
    }

    func testActivationRequiresCompleteSourceAndVerifiedNewActiveRevision() async throws {
        let f = try BackupFixture(activity: .inactive)
        let captured = try f.updatedTarget(activity: .active, revision: 1)
        let oldPlan = try f.plan(.manual, ordinal: 2, using: captured)
        let good = try f.manifest(oldPlan)
        await f.owner.setGenerations(current: good, lastGood: good.id)
        let model = try await f.prepare(.activate, generation: .current)
        let plan = try XCTUnwrap(model.review)
        try await f.finish(plan)
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .recoveryRequired)
        XCTAssertEqual(model.target?.record.activity, .inactive)

        f.controls.target = try f.updatedTarget(activity: .active, revision: f.target.record.revision.rawValue)
        await model.inspectOperation()?.value
        XCTAssertEqual(model.issue, .unknown)
        XCTAssertNotEqual(model.outcome, .confirmed(.activate))

        f.controls.target = try f.updatedTarget(activity: .active, revision: 3)
        await model.inspectOperation()?.value
        XCTAssertEqual(model.outcome, .confirmed(.activate))
        XCTAssertEqual(model.target?.record.activity, .active)
    }

    func testVerifiedDeactivationRequiresOwnerCommittedInactiveState() async throws {
        let f = try BackupFixture()
        let model = try await f.prepare(.deactivate)
        let plan = try XCTUnwrap(model.review)
        try await f.finish(plan)
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .recoveryRequired)
        f.controls.target = try f.updatedTarget(activity: .inactive, revision: 3)
        await model.inspectOperation()?.value
        XCTAssertEqual(model.outcome, .confirmed(.deactivate))
        XCTAssertEqual(model.target?.record.activity, .inactive)
    }

    func testFailedOriginalReinstallRetainsBackupAndFencesNewWork() async throws {
        let f = try BackupFixture()
        let previous = try f.manifest(f.plan(.manual, ordinal: 2))
        await f.owner.setGenerations(current: previous, lastGood: previous.id)
        let model = try await f.prepare(.manual)
        let plan = try XCTUnwrap(model.review)
        try await f.owner.setSnapshot(f.snapshot(plan, state: .failed))
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .failed)
        XCTAssertEqual(model.generations?.current, previous)
        XCTAssertEqual(model.submittedPlan?.originalPayload, plan.originalPayload)
        XCTAssertTrue(model.canReviewRecovery)
        XCTAssertNil(model.prepare(.manual))
        let count = await f.owner.forbiddenCalls
        XCTAssertEqual(count, 0)
    }

    func testForegroundHelperSignalAndInterruptionOnlyDriveOwnerReadback() async throws {
        let f = try BackupFixture()
        let model = try await f.prepare(.manual)
        let plan = try XCTUnwrap(model.review)
        let request = try DecisionRequest(id: f.ids.decision(12), operationID: plan.operation.operationID,
            attemptID: plan.operation.attemptID, generations: plan.generations, deadline: plan.deadline,
            choices: [.continueOperation, .cancelOperation])
        try await f.owner.setSnapshot(f.snapshot(plan, state: .waitingPrerequisites, prerequisite: .foregroundInteraction(request)))
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .helperForeground)
        XCTAssertNil(model.reportedManifest)
        model.disappear()
        try await f.owner.setSnapshot(f.snapshot(plan, state: .interrupted, revision: 11))
        await model.appear(scene: f.sceneSource)?.value
        XCTAssertEqual(model.outcome, .interrupted)
        XCTAssertNil(model.prepare(.manual))
        XCTAssertEqual(model.submittedPlan, plan)
        let interrupted = try f.snapshot(plan, state: .interrupted, revision: 11)
        let checkpoint = try RecoveryPlan(id: f.ids.observation(94).rawValue, snapshot: interrupted,
            currentScope: plan.scope, currentGenerations: plan.generations, action: .resumeLocalCheckpoint,
            checkpointDigest: DeterministicOperationFixture.digest(94), expiresAt: plan.deadline, issuedAt: f.clock.now())
        await f.owner.setRecovery(checkpoint)
        await model.reviewOriginalAppRecovery()?.value
        XCTAssertEqual(model.originalAppRecovery, .resumeLocalCheckpoint)
        let forbidden = await f.owner.forbiddenCalls
        let submitted = await f.owner.submissions
        XCTAssertEqual(forbidden, 0)
        XCTAssertEqual(submitted.count, 1)
    }

    func testUnknownSubmitRetainsExactAttemptAcrossReentryAndNeverRedispatches() async throws {
        let f = try BackupFixture()
        let model = try await f.prepare(.manual)
        let plan = try XCTUnwrap(model.review)
        await f.owner.failSubmit()
        await model.submit(plan)?.value
        XCTAssertEqual(model.outcome, .recoveryRequired)
        XCTAssertEqual(model.submittedPlan, plan)
        XCTAssertNil(model.submit(plan))

        let snapshot = try f.snapshot(plan, state: .recoveryRequired, certainty: .unknown)
        let recovery = try f.recovery(snapshot)
        await f.owner.setSnapshot(snapshot)
        await f.owner.setRecovery(recovery)
        try await f.owner.setResult(BackupOperationResult(plan: plan, disposition: .unknown,
            state: .recoveryRequired, effectCertainty: .unknown, recoveryPlan: recovery))
        let reopened = f.model(resuming: plan)
        await reopened.appear(scene: f.sceneSource)?.value
        await reopened.reviewOriginalAppRecovery()?.value
        XCTAssertEqual(reopened.outcome, .recoveryRequired)
        XCTAssertEqual(reopened.submittedPlan, plan)
        XCTAssertEqual(reopened.originalAppRecovery, .reconcileEffects)
        let submitted = await f.owner.submissions
        XCTAssertEqual(submitted, [plan])
    }

    func testWrongAttemptAndStaleRecoveryRevisionAreNeverAttributed() async throws {
        let f = try BackupFixture()
        let model = try await f.prepare(.manual)
        let plan = try XCTUnwrap(model.review)
        let otherPlan = try f.plan(.manual, ordinal: 4)
        try await f.owner.setSnapshot(f.snapshot(otherPlan, state: .running))
        await model.submit(plan)?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertEqual(model.outcome, .recoveryRequired)
        XCTAssertEqual(model.submittedPlan, plan)
        let oldSnapshot = try f.snapshot(plan, state: .recoveryRequired, certainty: .unknown)
        let pendingSnapshot = try f.snapshot(plan, state: .recoveryRequired, revision: 14, certainty: .unknown)
        await f.owner.setSnapshot(pendingSnapshot)
        try await f.owner.setRecovery(f.recovery(oldSnapshot))
        await model.reviewOriginalAppRecovery()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertNil(model.originalAppRecovery)
    }

    func testChangedDeviceGenerationDuringPlanningRejectsPlan() async throws {
        let f = try BackupFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        let gate = BackupTestGate()
        await f.owner.pausePlan(at: gate)
        let task = try XCTUnwrap(model.prepare(.manual))
        await gate.waitForArrival()
        f.controls.target = try f.updatedTarget(activity: .active, revision: 2, deviceGeneration: 8)
        await gate.release()
        await task.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertNil(model.review)
        let submitted = await f.owner.submissions
        XCTAssertTrue(submitted.isEmpty)
    }

    func testOwnerCompatibilityRejectionKeepsSelectedGenerationsUnchanged() async throws {
        let f = try BackupFixture()
        let current = try f.manifest(f.plan(.manual, ordinal: 2))
        let previous = try f.manifest(f.plan(.manual, ordinal: 3))
        await f.owner.setGenerations(current: current, previous: previous, lastGood: current.id)
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        await f.owner.rejectPlan()
        await model.prepare(.restore, generation: .previous)?.value
        XCTAssertEqual(model.issue, .invalid)
        XCTAssertNil(model.review)
        XCTAssertEqual(model.generations?.lastGood, current.id)
        XCTAssertEqual(model.generations?.previous, previous)
        let submitted = await f.owner.submissions
        XCTAssertTrue(submitted.isEmpty)
    }

    func testDeclinedExpiredAndCancelledApprovalsSendNoMutation() async throws {
        for expected in [InstalledPresentationIssue.declined, .expired, .cancelled, .stale] {
            let f = try BackupFixture()
            let model = try await f.prepare(.manual)
            let plan = try XCTUnwrap(model.review)
            switch expected {
            case .declined: f.controls.answer = .reject
            case .expired: f.controls.afterDecision = { f.clock.set(plan.deadline.instant) }
            case .cancelled: f.controls.decisionIssue = .cancelled
            default: f.controls.wrongAttempt = true
            }
            await model.submit(plan)?.value
            XCTAssertEqual(model.issue, expected)
            XCTAssertNil(model.submittedPlan)
            let submitted = await f.owner.submissions
            XCTAssertTrue(submitted.isEmpty)
        }
    }

    func testChangedPreviousGenerationDuringConsentCannotOverwriteAppData() async throws {
        let f = try BackupFixture()
        let current = try f.manifest(f.plan(.manual, ordinal: 2))
        let previous = try f.manifest(f.plan(.manual, ordinal: 3))
        await f.owner.setGenerations(current: current, previous: previous, lastGood: current.id)
        let model = try await f.prepare(.restore, generation: .previous)
        let plan = try XCTUnwrap(model.review)
        let gate = BackupTestGate()
        f.controls.decisionGate = gate
        let task = try XCTUnwrap(model.submit(plan))
        await gate.waitForArrival()
        await f.owner.setGenerations(current: current, lastGood: current.id)
        await gate.release()
        await task.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertNil(model.submittedPlan)
        let submitted = await f.owner.submissions
        XCTAssertTrue(submitted.isEmpty)
    }

    func testSceneDepartureDuringCatalogAndConsentDetachesWithoutDispatch() async throws {
        let f = try BackupFixture()
        let model = f.model()
        let catalogGate = BackupTestGate()
        await f.owner.pauseCatalog(at: catalogGate)
        let reading = try XCTUnwrap(model.appear(scene: f.sceneSource))
        await catalogGate.waitForArrival()
        model.disappear()
        await catalogGate.release()
        await reading.value
        XCTAssertNil(model.generations)

        await model.appear(scene: f.sceneSource)?.value
        await model.prepare(.manual)?.value
        let plan = try XCTUnwrap(model.review)
        let gate = BackupTestGate()
        f.controls.decisionGate = gate
        let authorizing = try XCTUnwrap(model.submit(plan))
        await gate.waitForArrival()
        model.disappear()
        await gate.release()
        await authorizing.value
        XCTAssertNil(model.review)
        XCTAssertNil(model.outcome)
        let submitted = await f.owner.submissions
        let forbidden = await f.owner.forbiddenCalls
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertEqual(forbidden, 0)
    }

    func testSceneDepartureAfterSubmitStillPreservesTheOriginalAttempt() async throws {
        let f = try BackupFixture()
        let model = try await f.prepare(.manual)
        let plan = try XCTUnwrap(model.review)
        let gate = BackupTestGate()
        await f.owner.pauseSubmit(at: gate)
        let sending = try XCTUnwrap(model.submit(plan))
        await gate.waitForArrival()
        XCTAssertEqual(model.outcome, .awaitingOwner)
        model.disappear()
        await gate.release()
        await sending.value
        XCTAssertEqual(model.submittedPlan, plan)
        XCTAssertEqual(model.outcome, .recoveryRequired)
        try await f.finish(plan)
        await model.appear(scene: f.sceneSource)?.value
        XCTAssertEqual(model.outcome, .confirmed(.manual))
        let submitted = await f.owner.submissions
        XCTAssertEqual(submitted, [plan])
        let cancelled = await f.owner.handoffCancelled
        XCTAssertFalse(cancelled)
    }

    func testAccountTransferHasSeparateApprovalAndOnlyStagesProtectedCandidate() async throws {
        let f = try BackupFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        await model.chooseAccountTransfer()?.value
        XCTAssertEqual(model.accountTransfer, .review)
        XCTAssertNil(model.submittedPlan)
        let before = await f.owner.imports
        XCTAssertEqual(before, [])

        try await f.owner.setCandidate(f.candidate())
        await model.stageAccountTransfer()?.value
        XCTAssertEqual(model.accountTransfer, .staged)
        XCTAssertEqual(model.transferRecovery?.operation, f.input.operation)
        XCTAssertEqual(f.controls.disclosures, [.accountTransfer])
        XCTAssertNil(model.stageAccountTransfer())
        XCTAssertNil(model.chooseAccountTransfer())
        let submitted = await f.owner.submissions
        let imported = await f.owner.imports
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertEqual(imported, [f.input])
    }

    func testAccountTransferRejectsWrongScopeAndRetainsUncertainOriginalOperation() async throws {
        let f = try BackupFixture()
        let foreign = try BackupFixture(installationOrdinal: 82)
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        f.controls.input = foreign.input
        await model.chooseAccountTransfer()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertEqual(model.accountTransfer, .idle)
        f.controls.input = f.input
        await model.chooseAccountTransfer()?.value
        try await f.owner.setCandidate(foreign.candidate())
        await model.stageAccountTransfer()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertEqual(model.accountTransfer, .recoveryRequired)
        XCTAssertEqual(model.transferRecovery?.operation, f.input.operation)
        model.disappear()
        await model.appear(scene: f.sceneSource)?.value
        XCTAssertNil(model.chooseAccountTransfer())
        XCTAssertNil(model.stageAccountTransfer())
        XCTAssertNil(model.prepare(.manual))
        let imported = await f.owner.imports
        XCTAssertEqual(imported, [f.input])
    }

    func testInterruptedAccountTransferReopensWithExactCandidateReadbackAndNoSecondImport() async throws {
        let f = try BackupFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        await model.chooseAccountTransfer()?.value
        await model.stageAccountTransfer()?.value
        XCTAssertEqual(model.accountTransfer, .recoveryRequired)
        let recovery = try XCTUnwrap(model.transferRecovery)
        let reopened = f.model(resumingTransfer: recovery)
        await reopened.appear(scene: f.sceneSource)?.value
        await reopened.inspectAccountTransfer()?.value
        XCTAssertEqual(reopened.issue, .unknown)
        XCTAssertEqual(reopened.accountTransfer, .recoveryRequired)
        let foreign = try BackupFixture(installationOrdinal: 5)
        try await f.owner.setCandidate(foreign.candidate())
        await reopened.inspectAccountTransfer()?.value
        XCTAssertEqual(reopened.issue, .stale)
        try await f.owner.setCandidate(f.candidate())
        await reopened.inspectAccountTransfer()?.value
        XCTAssertEqual(reopened.accountTransfer, .staged)
        XCTAssertEqual(reopened.transferRecovery, recovery)
        let imported = await f.owner.imports
        let reads = await f.owner.transferReadbacks
        XCTAssertEqual(imported, [f.input])
        XCTAssertEqual(reads, [recovery, recovery, recovery])
    }

    func testBackupDecisionIsFencedToTheInitiatingForegroundScene() async throws {
        let f = try BackupFixture()
        let broker = SceneDecisionBroker(clock: f.clock)
        let origin = f.scene
        let other = IdentityDecisionScene(sceneID: ScenePresentationID(),
            registration: SceneRegistrationIdentity(generation: 1), activitySequence: 1)
        let updates = await broker.registerScene(origin.sceneID, identity: origin.registration)
        let stream = try XCTUnwrap(updates)
        _ = await broker.registerScene(other.sceneID, identity: other.registration)
        await broker.setScene(origin.sceneID, identity: origin.registration, transitionSequence: 1, active: true)
        await broker.setScene(other.sceneID, identity: other.registration, transitionSequence: 1, active: true)
        let plan = try f.plan(.deactivate, ordinal: 1)
        let request = try DecisionRequest(id: f.ids.decision(), operationID: plan.operation.operationID,
            attemptID: plan.operation.attemptID, generations: plan.generations,
            deadline: .after(nanoseconds: 20_000_000_000, using: f.clock), choices: [.approve, .reject])
        let disclosure = BackupDecisionDisclosure.appData(.deactivate, nil)
        let answerTask = Task {
            try await broker.requestBackup(request, disclosure: disclosure, scene: origin, validity: IdentityDecisionValidity())
        }
        defer { answerTask.cancel() }
        for await event in stream {
            guard case .assignment(let value?) = event else { continue }
            XCTAssertEqual(value.sceneID, origin.sceneID)
            XCTAssertEqual(value.backupDisclosure, disclosure)
            let answer = DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                generations: request.generations, choice: .approve)
            let spoofed = SceneDecisionAssignment(request: request, sceneID: other.sceneID, registration: other.registration,
                presentationID: value.presentationID, backupDisclosure: disclosure)
            do {
                try await broker.submitAnswer(spoofed, answer: answer)
                XCTFail("An unrelated scene must not approve the backup.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
            try await broker.submitAnswer(value, answer: answer)
            let received = try await answerTask.value
            XCTAssertEqual(received, answer)
            break
        }
        await broker.unregisterScene(origin.sceneID, stoppedAt: 1)
        await broker.unregisterScene(other.sceneID, stoppedAt: 1)
    }

    #if os(iOS)
    func testBackupManagementRendersInTheApplicationHost() throws {
        let f = try BackupFixture()
        let controller = UIHostingController(rootView: BackupManagementView(model: f.model(), scene: f.sceneSource))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()
        XCTAssertTrue(controller.isViewLoaded)
        XCTAssertNotNil(controller.view)
    }
    #endif

    func testPresentationAndStorageDiagnosticsDoNotExposeProtectedIdentifiers() async throws {
        let f = try BackupFixture()
        let plan = try f.plan(.manual, ordinal: 2)
        let manifest = try f.manifest(plan, complete: false)
        await f.owner.setGenerations(current: manifest)
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        let retained = try XCTUnwrap(model.generations)
        let error = await f.owner.storageFailure()
        let text = [String(describing: f.target), String(reflecting: retained), String(reflecting: manifest),
                    String(reflecting: f.input), String(describing: error), String(reflecting: error),
                    InstalledPresentationIssue(error).message].joined()
        XCTAssertEqual(error.code, .persistenceFailure)
        for sentinel in ["private-slot", "private-original", "private-backup-path", "private-owner-diagnostic",
                         f.target.record.scope.installationID.rawValue.uuidString, f.input.id.uuidString] {
            XCTAssertFalse(text.contains(sentinel), sentinel)
        }
    }
}

@MainActor
private final class BackupFixtureControls {
    var target: BackupManagementTarget?
    var transferScope: AccountTeamScope?
    var input: ProtectedTransferInput?
    var answer: DecisionChoice = .approve
    var decisionGate: BackupTestGate?
    var decisionIssue: InstalledPresentationIssue?
    var afterDecision: (() -> Void)?
    var wrongAttempt = false
    var disclosures: [BackupDecisionDisclosure] = []
}

@MainActor
private struct BackupFixture {
    let ids = DeterministicTestIdentifiers(namespace: 25)
    let clock = BackupTestClock()
    let controls = BackupFixtureControls()
    let target: BackupManagementTarget
    let transfer: AccountTeamScope
    let input: ProtectedTransferInput
    let owner: BackupTestOwner
    let date = Date(timeIntervalSince1970: 1_700_000_025)
    let scene = IdentityDecisionScene(sceneID: ScenePresentationID(), registration: SceneRegistrationIdentity(generation: 1),
                                      activitySequence: 1)

    var sceneSource: @MainActor @Sendable () -> IdentityDecisionScene? {
        let scene = scene
        return { scene }
    }

    init(bundle: String = "com.example.private-slot", deviceOrdinal: UInt32 = 1, installationOrdinal: UInt32 = 1,
         activity: InstalledApplicationActivity = .active) throws {
        let key = InstalledApplicationKey(deviceID: ids.device(deviceOrdinal), effectiveBundleID: EffectiveBundleID(bundle))
        let scope = try Scope(installationID: ids.installation(installationOrdinal), accountID: ids.account(),
                              deviceID: key.deviceID, appID: .installed(key))
        let accountScope = try Scope(installationID: scope.installationID, accountID: ids.account())
        transfer = try AccountTeamScope(scope: accountScope, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
        input = try ProtectedTransferInput(input: SecretInput(id: ids.observation(9).rawValue, issuer: .appPresentation,
            intendedConsumer: .accountTransfer, purpose: .accountTransfer,
            operation: Self.operation(ids, 7), scope: accountScope, generations: transfer.generations,
            deadline: BackupTestOwner.deadline))
        let record = try Self.record(scope: scope, key: key, id: InstalledAppID(ids.observation(10).rawValue),
                                     revision: 2, activity: activity)
        let selection = try Self.selection(record: record, deviceGeneration: 1)
        target = BackupManagementTarget(record: record, selection: selection, originalPayload: try Self.artifact(2, "ipa"),
            helper: try BackupHelperIdentity(effectiveBundleID: EffectiveBundleID("com.example.private-helper"),
                version: "1", artifact: Self.artifact(3, "ipa")), roots: [.documents, .library])
        controls.target = target
        controls.transferScope = transfer
        controls.input = input
        owner = BackupTestOwner(ids: ids, scope: scope)
    }

    func model(resuming: BackupPlan? = nil, resumingTransfer: BackupTransferRecoveryContext? = nil) -> BackupManagementModel {
        let controls = controls
        let owner = owner
        let access = BackupManagementAccess(owner: owner, clock: clock, currentTarget: { controls.target },
            generationIDs: { try await owner.catalog($0) }, readResult: { try await owner.result($0) },
            currentTransferScope: { controls.transferScope }, chooseTransferInput: { _ in controls.input },
            readTransferCandidate: { await owner.transferCandidate($0) })
        return BackupManagementModel(access: access, decide: { request, disclosure, _, validity in
            controls.disclosures.append(disclosure)
            if let gate = controls.decisionGate { await gate.pause() }
            controls.afterDecision?()
            if let issue = controls.decisionIssue { throw issue }
            guard validity.isCurrent else { throw InstalledPresentationIssue.cancelled }
            return DecisionAnswer(requestID: request.id, operationID: request.operationID,
                attemptID: controls.wrongAttempt ? AttemptID(rawValue: UUID()) : request.attemptID,
                generations: request.generations, choice: controls.answer)
        }, resuming: resuming, resumingTransfer: resumingTransfer)
    }

    func prepare(_ kind: BackupOperationKind, generation: BackupGeneration? = nil) async throws -> BackupManagementModel {
        let model = model()
        await model.appear(scene: sceneSource)?.value
        let task = try XCTUnwrap(model.prepare(kind, generation: generation))
        await task.value
        XCTAssertNotNil(model.review)
        return model
    }

    func updatedTarget(activity: InstalledApplicationActivity, revision: UInt64, deviceGeneration: UInt64 = 1)
        throws -> BackupManagementTarget {
        let record = try Self.record(scope: target.record.scope, key: target.record.key,
            id: target.record.installedApplicationID, revision: revision, activity: activity)
        return try BackupManagementTarget(record: record, selection: Self.selection(record: record, deviceGeneration: deviceGeneration),
            originalPayload: target.originalPayload, helper: target.helper, roots: target.roots)
    }

    func plan(_ kind: BackupOperationKind, ordinal: UInt32, using target: BackupManagementTarget? = nil) throws -> BackupPlan {
        let target = target ?? self.target
        return try BackupTestOwner.plan(ids: ids, request: target.request(kind, from: nil), context: target.selection,
                                        ordinal: ordinal, lastGood: nil)
    }

    func manifest(_ plan: BackupPlan, complete: Bool = true) throws -> BackupManifest {
        let artifact = try Self.artifact(25, "backup-manifest")
        let digest = artifact.id.digest.digest
        let id = BackupID(recordID: plan.reservedBackupRecordID, manifestDigest: BackupManifestDigest(digest: digest))
        let response = HelperResponse(callbackID: ids.observation(30).rawValue, operation: plan.operation,
            helperNonce: plan.helperNonce, backupID: id, scope: plan.scope, generations: plan.generations, manifestReceipt: artifact)
        return try BackupManifest(plan: plan, receipt: plan.accept(response, at: BackupTestOwner.now), capturedAt: date,
            operatingSystemVersion: "18.0", profileMappingRevision: 1, groupMappingRevision: 1,
            capturedRoots: complete ? plan.request.roots : [.documents],
            exclusions: complete ? [] : [BackupExclusion(root: .library, reason: .ownerPolicy)],
            skippedEntries: complete ? [] : [BackupSkippedEntry(root: .library,
                path: try BackupRelativePath(rawValue: "private-backup-path"), reason: .permissionDenied)],
            entries: [], completeness: complete ? .complete : .incomplete,
            integrityEvidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest))
    }

    func result(_ plan: BackupPlan, manifest: BackupManifest) throws -> BackupOperationResult {
        try BackupOperationResult(plan: plan, disposition: .confirmed, state: .succeeded, effectCertainty: .confirmed, manifest: manifest)
    }

    func finish(_ plan: BackupPlan) async throws {
        let manifest = try manifest(plan)
        await owner.store(manifest)
        try await owner.setResult(result(plan, manifest: manifest))
        try await owner.setSnapshot(snapshot(plan, state: .succeeded))
    }

    func snapshot(_ plan: BackupPlan, state: OperationState, revision: UInt64 = 10, certainty: EffectCertainty? = nil,
                  prerequisite: OperationPrerequisite? = nil) throws -> OperationSnapshot {
        let context = try FrozenContext(operationID: plan.operation.operationID, scope: plan.scope,
            configurationRevision: plan.selection.configurationRevision, generations: plan.generations,
            deadline: OperationDeadline(instant: date.addingTimeInterval(60)), interactionPolicy: .foreground)
        let operation = try OperationPlan(kind: plan.operationKind, context: context,
            requestID: XCTUnwrap(plan.operation.requestID), version: plan.planVersion, deadline: plan.deadline)
        let effectID = ids.effect(90)
        let subjects: [EvidenceSubjectID] = [.installedApplication(plan.target.key), .device(plan.target.key.deviceID)]
        let intent = OperationEffectIntent(operationID: plan.operation.operationID, effectID: effectID,
            attemptID: plan.operation.attemptID, planVersion: plan.planVersion, kind: .backupTransfer, scope: plan.scope,
            generations: plan.generations, subjectIDs: subjects, deadline: plan.deadline, requiresObservation: true)
        let evidence = RedactedEvidence(level: .independentlyObserved)
        var effects: [OperationEffect] = []
        if state == .succeeded || certainty == .partial {
            let certainty = certainty ?? .confirmed
            let receipt = EffectReceipt(operationID: operation.operationID, effectID: effectID, scope: plan.scope,
                generations: plan.generations, subjectIDs: subjects, recordedAt: date, certainty: certainty, evidence: evidence)
            let observation = state == .succeeded ? Observation(id: ids.observation(90), operationID: operation.operationID,
                effectID: effectID, scope: plan.scope, generations: plan.generations, subjectIDs: subjects,
                observedAt: date, evidence: evidence) : nil
            try effects.append(OperationEffect(restoring: intent, status: state == .succeeded ? .observed : .acknowledged,
                certainty: certainty, receipt: receipt, observation: observation))
        } else if certainty == .unknown {
            try effects.append(OperationEffect(restoring: intent, status: .unknown, certainty: .unknown, receipt: nil, observation: nil))
        }
        let completion = state == .succeeded ? OperationCommitReceipt(operationID: operation.operationID,
            attemptID: plan.operation.attemptID, planVersion: plan.planVersion, observedEffectIDs: [effectID],
            outcomeDigest: plan.planVersion.digest, committedAt: date) : nil
        let snapshotRevision = EventSequence(rawValue: revision)
        return try OperationSnapshot(restoring: operation, attemptID: plan.operation.attemptID, revision: snapshotRevision,
            state: state, phase: .backup, progress: OperationProgress(completedUnits: 1, totalUnits: 2, sequence: snapshotRevision),
            effects: effects, cancellationRequested: false, failure: state == .failed ? BackupTestOwner.failure(.persistenceFailure) : nil,
            completion: completion, waitingPrerequisite: prerequisite, recoveryReason: state == .recoveryRequired
                ? (certainty == .partial ? .partialEffect : .effectOutcomeUnknown) : nil, executionMode: .normal, retryOf: nil)
    }

    func recovery(_ snapshot: OperationSnapshot) throws -> RecoveryPlan {
        try RecoveryPlan(id: ids.observation(91).rawValue, snapshot: snapshot, currentScope: snapshot.scope,
            currentGenerations: snapshot.generations, action: .reconcileEffects,
            effectIDs: Set(snapshot.effects.map(\.intent.effectID)), expiresAt: snapshot.plan.deadline, issuedAt: clock.now())
    }

    func candidate() throws -> AccountTransferCandidate {
        try AccountTransferCandidate(id: AccountTransferCandidateID(rawValue: ids.observation(92).rawValue), operation: input.operation,
            scope: transfer, revision: TransferCandidateRevision(rawValue: 1),
            emailLocator: AccountEmailLocator(rawValue: "private-transfer@example.test"), claimedIdentity: nil,
            stagedMaterial: SecretRef(id: ids.observation(93).rawValue, owner: .accountTransfer, purpose: .accountTransfer,
                scope: transfer.scope, generations: transfer.generations, protectionClass: .transferMaterial),
            deadline: input.deadline)
    }

    nonisolated static func operation(_ ids: DeterministicTestIdentifiers, _ ordinal: UInt32) -> OperationIdentity {
        OperationIdentity(operationID: ids.operation(ordinal), attemptID: ids.attempt(ordinal), requestID: ids.request(ordinal))
    }

    static func record(scope: Scope, key: InstalledApplicationKey, id: InstalledAppID, revision: UInt64,
                       activity: InstalledApplicationActivity) throws -> InstalledApplicationRecord {
        try InstalledApplicationRecord(installedApplicationID: id, key: key, revision: InstalledApplicationRevision(rawValue: revision),
            scope: scope, mainBundlePath: BundleRelativePath(rawValue: "Payload/App.app"), originalMainBundleID: OriginalBundleID("com.example.private-original"),
            extensions: [], appGroups: [], releaseID: nil, artifactID: nil, manifestID: nil, signer: nil, profileBindings: [],
            version: "1", build: "2", installedAt: Date(timeIntervalSince1970: 1), activity: activity,
            evidence: RedactedEvidence(level: .independentlyObserved))
    }

    static func selection(record: InstalledApplicationRecord, deviceGeneration: UInt64) throws -> SelectionContext {
        try SelectionContext(scope: record.scope,
            selectedApplications: [.installed(id: record.installedApplicationID, key: record.key, revision: record.revision)],
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1), device: DeviceGeneration(rawValue: deviceGeneration)),
            interactionPolicy: .foreground, deadline: BackupTestOwner.deadline)
    }

    static func artifact(_ value: UInt8, _ kind: String) throws -> ArtifactRef {
        try ArtifactRef(id: ArtifactID(digest: ArtifactContentDigest(digest: DeterministicOperationFixture.digest(value)),
                                      kind: ArtifactKindID(kind)), byteCount: 128,
                        storageReferenceID: DeterministicTestIdentifiers(namespace: 25).observation(UInt32(value)).rawValue)
    }
}

private final class BackupTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = BackupTestOwner.now
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ newValue: MonotonicInstant) { lock.withLock { instant = newValue } }
}

private actor BackupTestGate {
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var parked: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { parked in
            self.parked = parked
            entered = true
            waiter?.resume()
            waiter = nil
        }
    }

    func waitForArrival() async {
        if !entered { await withCheckedContinuation { waiter = $0 } }
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}

private actor BackupTestOwner: BackupsPort {
    static let now = MonotonicInstant(uptimeNanoseconds: 100)
    static let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))
    let ids: DeterministicTestIdentifiers
    let scope: Scope
    private var generations = BackupGenerationIDs(current: nil, previous: nil, lastGood: nil)
    private var manifests: [BackupID: BackupManifest] = [:]
    private var latest: OperationSnapshot?
    private var result: BackupOperationResult?
    private var recovery: RecoveryPlan?
    private var candidate: AccountTransferCandidate?
    private var catalogFails = false
    private var planRejected = false
    private var submitFails = false
    private var planGate: BackupTestGate?
    private var catalogGate: BackupTestGate?
    private var submitGate: BackupTestGate?
    private(set) var submissions: [BackupPlan] = []
    private(set) var imports: [ProtectedTransferInput] = []
    private(set) var reconciliations: [OperationID] = []
    private(set) var transferReadbacks: [BackupTransferRecoveryContext] = []
    private(set) var handoffCancelled = false
    private(set) var forbiddenCalls = 0

    init(ids: DeterministicTestIdentifiers, scope: Scope) {
        self.ids = ids
        self.scope = scope
    }

    func setGenerations(current: BackupManifest?, previous: BackupManifest? = nil, lastGood: BackupID? = nil) {
        if let current { store(current) }
        if let previous { store(previous) }
        generations = BackupGenerationIDs(current: current?.id, previous: previous?.id, lastGood: lastGood)
    }

    func store(_ manifest: BackupManifest) { manifests[manifest.id] = manifest }
    func setSnapshot(_ value: OperationSnapshot) { latest = value }
    func setResult(_ value: BackupOperationResult) { result = value }
    func setRecovery(_ value: RecoveryPlan) { recovery = value }
    func setCandidate(_ value: AccountTransferCandidate) { candidate = value }
    func failCatalog() { catalogFails = true }
    func rejectPlan() { planRejected = true }
    func failSubmit() { submitFails = true }
    func pausePlan(at gate: BackupTestGate) { planGate = gate }
    func pauseCatalog(at gate: BackupTestGate) { catalogGate = gate }
    func pauseSubmit(at gate: BackupTestGate) { submitGate = gate }

    func catalog(_ record: InstalledApplicationRecord) async throws -> BackupGenerationIDs {
        if let gate = catalogGate {
            catalogGate = nil
            await gate.pause()
        }
        guard !catalogFails, record.scope == scope else { throw storageFailure() }
        return generations
    }

    func plan(_ request: BackupRequest, context: SelectionContext) async throws -> BackupPlan {
        if let gate = planGate {
            planGate = nil
            await gate.pause()
        }
        if planRejected { throw Self.failure(.invalidInput) }
        return try Self.plan(ids: ids, request: request, context: context, ordinal: 1,
                             lastGood: generations.lastGood.flatMap { manifests[$0] })
    }

    static func plan(ids: DeterministicTestIdentifiers, request: BackupRequest, context: SelectionContext,
                     ordinal: UInt32, lastGood: BackupManifest?) throws -> BackupPlan {
        try BackupPlan(request: request, selection: context, operation: BackupFixture.operation(ids, ordinal),
            planVersion: OperationPlanVersion(revision: 1, digest: DeterministicOperationFixture.digest(9)),
            reservedBackupRecordID: BackupRecordID(ids.observation(ordinal).rawValue), helperNonce: ids.effect(ordinal).rawValue,
            expectedTransferRootID: ids.observation(10 + ordinal).rawValue, lastGoodBackup: lastGood, issuedAt: now)
    }

    func submit(_ plan: BackupPlan, idempotencyKey: RequestID) async throws -> OperationHandle {
        try plan.validateIdempotencyKey(idempotencyKey)
        submissions.append(plan)
        if let gate = submitGate {
            submitGate = nil
            await gate.pause()
        }
        handoffCancelled = Task.isCancelled
        if submitFails { throw Self.failure(.unknownOutcome) }
        return OperationHandle(operationID: plan.operation.operationID, cursor: EventSequence(rawValue: 10))
    }

    func acceptHelper(_ response: HelperResponse) async throws -> HelperReceipt { throw forbidden() }
    func inspect(_ backup: BackupID) async throws -> BackupManifest {
        guard let manifest = manifests[backup] else { throw storageFailure() }
        return manifest
    }
    func restore(_ request: RestoreRequest, idempotencyKey: RequestID) async throws -> OperationHandle { throw forbidden() }
    func importAccount(_ input: ProtectedTransferInput) async throws -> AccountTransferCandidate {
        imports.append(input)
        guard let candidate else { throw Self.failure(.unknownOutcome) }
        return candidate
    }
    func transferCandidate(_ recovery: BackupTransferRecoveryContext) -> AccountTransferCandidate? {
        transferReadbacks.append(recovery)
        return candidate
    }
    func delete(_ id: BackupID, authorization: DeleteAuthorization) async throws { throw forbidden() }
    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        guard let latest else { throw storageFailure() }
        return latest
    }
    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> { throw forbidden() }
    func cancel(_ id: OperationID) async throws -> CancelDisposition { throw forbidden() }
    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        reconciliations.append(id)
        guard let recovery else { throw storageFailure() }
        return recovery
    }
    func result(_ operation: OperationIdentity) throws -> BackupOperationResult {
        guard let result else { throw storageFailure() }
        return result
    }
    func storageFailure() -> Failure {
        Failure(classification: Self.failure(.persistenceFailure).classification, operationID: ids.operation(),
                attemptID: ids.attempt(), scope: scope)
    }
    private func forbidden() -> Failure {
        forbiddenCalls += 1
        return Self.failure(.invariantViolation)
    }
    static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(domain: .persistence, code: code, phase: .observing,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}
