import Foundation
import XCTest
import ByStoreDomain
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import ByStore

@MainActor
final class BSTAPP0022Tests: XCTestCase {
    func testRosterRejectsDuplicateSlotsAndSameBundleFromAnotherDevice() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f)
        for foreign in [false, true] {
            let model = f.model(owner, read: { request in
                let rows = try foreign ? [f.slot(request, device: f.ids.device(9))] : [f.slot(request), f.slot(request)]
                return f.inventory(request, slots: rows)
            })
            await model.appear(f.context)?.value
            XCTAssertEqual(model.status, .unavailable(.invalid))
            XCTAssertTrue(model.slots.isEmpty)
        }
    }

    func testStaleInventoryAndStorageFailurePreserveReadOnlyLastGood() async throws {
        let f = try InstalledFixture()
        let sequence = InstalledSequence()
        let model = f.model(InstalledOwner(f), read: { request in
            switch await sequence.next() {
            case 1: return try f.inventory(request, revision: 3, slots: [f.slot(request)])
            case 2: return try f.inventory(request, revision: 2, slots: [f.slot(request)])
            default: throw f.failure(.persistenceFailure, phase: .cleaning)
            }
        })
        await model.appear(f.context)?.value
        let first = try XCTUnwrap(model.slots.first)
        model.select(first)
        XCTAssertTrue(model.canPrepare(.remove, slot: first))
        for expected in [InstalledPresentationIssue.stale, .storage] {
            await model.reload()?.value
            XCTAssertEqual(model.status, .unavailable(expected))
            XCTAssertEqual(model.selectedSlot, first)
            XCTAssertFalse(model.canPrepare(.remove, slot: first))
            XCTAssertNil(model.prepare(.remove, for: first))
        }
    }

    func testSlotReplacementRetiresPreviousDetailAndActions() async throws {
        let f = try InstalledFixture()
        let sequence = InstalledSequence()
        let model = f.model(InstalledOwner(f), read: { request in
            let revision = await sequence.next()
            return try f.inventory(request, revision: UInt64(revision), slots: [
                f.slot(request, installedOrdinal: UInt8(revision), observation: TimeInterval(revision)),
            ])
        })
        await model.appear(f.context)?.value
        let old = try XCTUnwrap(model.slots.first)
        model.select(old)
        await model.reload()?.value
        let replacement = try XCTUnwrap(model.slots.first)
        XCTAssertEqual(old.id, replacement.id)
        XCTAssertNotEqual(old.identity, replacement.identity)
        XCTAssertNil(model.selectedSlot)
        XCTAssertNil(model.prepare(.remove, for: old))
        model.select(replacement)
        XCTAssertTrue(model.canPrepare(.remove, slot: replacement))
    }

    func testChangedAccountCannotReceiveLateRosterFromSamePhysicalSlot() async throws {
        let f = try InstalledFixture()
        let foreign = try f.makeContext(accountOrdinal: 8)
        let gate = InstalledLatch()
        let model = f.model(InstalledOwner(f), read: { request in
            if request.context == f.context {
                await gate.pause()
                return try f.inventory(request, slots: [f.slot(request)])
            }
            return f.inventory(request, slots: [])
        })
        let first = try XCTUnwrap(model.appear(f.context))
        await gate.entered()
        await model.appear(foreign)?.value
        await gate.release()
        await first.value
        XCTAssertEqual(model.context, foreign)
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(model.slots.isEmpty)
    }

    func testExpiredRosterCannotSupplyAnAction() async throws {
        let f = try InstalledFixture()
        let clock = InstalledClock()
        let model = f.model(InstalledOwner(f), clock: clock, read: { request in
            clock.set(f.deadline.instant)
            return try f.inventory(request, slots: [f.slot(request)])
        })
        await model.appear(f.context)?.value
        XCTAssertEqual(model.status, .unavailable(.expired))
        XCTAssertTrue(model.slots.isEmpty)
    }

    func testEligibleUpdatePreservesExactReleaseTrackAndPermissionDeltas() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f)
        let model = f.model(owner, read: { request in
            try f.inventory(request, slots: [f.slot(request, eligibility: .update)])
        })
        await model.appear(f.context)?.value
        let slot = try XCTUnwrap(model.slots.first)
        model.select(slot)
        let offer = try XCTUnwrap(slot.update)
        XCTAssertEqual(offer.release.key.trackID.rawValue, "stable")
        XCTAssertEqual(offer.permissionChanges?.first?.added.first?.value, "Photo access")
        XCTAssertEqual(slot.targets.count, 2)
        XCTAssertNotEqual(slot.targets.first?.expiresAt, slot.targets.last?.expiresAt)
        await model.prepare(.update, for: slot)?.value
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.plan.command, .update)
        XCTAssertEqual(review.plan.acquisition?.releaseID, offer.release.id)
        XCTAssertEqual(review.plan.selection.expectedInstalledRevisions.first?.installedApplicationID, slot.record?.installedApplicationID)
        await model.submit(review)?.value
        let calls = await owner.counts
        XCTAssertEqual(calls.submissions, 1)
    }

    func testUnrelatedSourceReleaseAndUnprovenEligibilityCannotBeOffered() async throws {
        let f = try InstalledFixture()
        let model = f.model(InstalledOwner(f), read: { request in
            try f.inventory(request, slots: [f.slot(request, eligibility: .update, foreignRelease: true)])
        })
        await model.appear(f.context)?.value
        XCTAssertEqual(model.status, .unavailable(.stale))
        XCTAssertTrue(model.slots.isEmpty)

        let unverified = f.model(InstalledOwner(f), read: { request in
            try f.inventory(request, slots: [f.slot(request, evidence: .claim)])
        })
        await unverified.appear(f.context)?.value
        XCTAssertEqual(unverified.status, .unavailable(.invalid))
        XCTAssertTrue(unverified.slots.isEmpty)
    }

    func testUpdateCannotSubstituteHeldReleaseDuringPrepare() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f, substituteRelease: true)
        let model = f.model(owner, read: { request in
            try f.inventory(request, slots: [f.slot(request, eligibility: .update)])
        })
        await model.appear(f.context)?.value
        let slot = try XCTUnwrap(model.slots.first)
        model.select(slot)
        await model.prepare(.update, for: slot)?.value
        XCTAssertNil(model.review)
        XCTAssertEqual(model.actionIssue, .stale)
        let calls = await owner.counts
        XCTAssertEqual(calls.submissions, 0)
    }

    func testProfileRenewalAndFullResignAreDistinctAndMissingPayloadNeverFallsBack() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f)
        let model = f.model(owner, read: { request in
            try f.inventory(request, slots: [f.slot(request, eligibility: .refreshOnly)])
        })
        await model.appear(f.context)?.value
        let slot = try XCTUnwrap(model.slots.first)
        model.select(slot)
        XCTAssertEqual(slot.offers[.fullResign], .blocked(.missingPayload))
        XCTAssertNil(model.prepare(.fullResign, for: slot))
        await model.prepare(.profileRefresh, for: slot)?.value
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.plan.command.operationKind, .profileRefresh)
        XCTAssertNil(review.plan.inputArtifact)
        XCTAssertNil(review.plan.signingPlan)
        XCTAssertEqual(review.plan.expectedInstalledApplications.first?.signer, slot.record?.signer)

        let resign = f.model(owner, read: { request in
            try f.inventory(request, slots: [f.slot(request, eligibility: .resign)])
        })
        await resign.appear(f.context)?.value
        let retained = try XCTUnwrap(resign.slots.first)
        resign.select(retained)
        await resign.prepare(.fullResign, for: retained)?.value
        XCTAssertEqual(resign.review?.plan.command, .fullResign)
        XCTAssertEqual(resign.review?.plan.inputArtifact, retained.retainedArtifact)
    }

    func testChangedSignerInvalidatesTheProfileOnlyPlanWithoutSubmitting() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f, substituteSigner: true)
        let model = f.model(owner, read: { request in
            try f.inventory(request, slots: [f.slot(request, eligibility: .refreshOnly)])
        })
        await model.appear(f.context)?.value
        let slot = try XCTUnwrap(model.slots.first)
        model.select(slot)
        await model.prepare(.profileRefresh, for: slot)?.value
        XCTAssertNil(model.review)
        XCTAssertEqual(model.actionIssue, .stale)
        let calls = await owner.counts
        XCTAssertEqual(calls.submissions, 0)
    }

    func testBatchUsesOwnerOrderAndExactInstalledRevisionSet() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f)
        let model = f.model(owner, read: { request in
            let first = try f.slot(request, eligibility: .refreshOnly)
            let second = try f.slot(request, ordinal: 2, eligibility: .refreshOnly)
            return f.inventory(request, slots: [first, second], order: [second.id, first.id])
        })
        await model.appear(f.context)?.value
        XCTAssertTrue(model.canPrepareBatch)
        await model.prepareBatch()?.value
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.plan.command.operationKind, .profileRefresh)
        XCTAssertEqual(review.slots.map(\.id), Array(model.slots.reversed()).map(\.id))
        XCTAssertEqual(review.plan.selection.scope, f.context.scope)
        XCTAssertEqual(review.plan.selection.expectedInstalledRevisions.map(\.key), review.slots.map(\.id))
    }

    func testForegroundReviewUsesExistingBrokerAndExactCommand() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f)
        let clock = InstalledClock()
        let broker = SceneDecisionBroker(clock: clock, waitForDeadline: { _ in try await Task.sleep(nanoseconds: 30_000_000_000) })
        let origin = f.scene
        let channel = await broker.registerScene(origin.sceneID, identity: origin.registration)
        var updates = try XCTUnwrap(channel).makeAsyncIterator()
        await broker.setScene(origin.sceneID, identity: origin.registration, transitionSequence: 1, active: true)
        let model = f.model(owner, decide: { request, disclosure, scene, validity in
            try await broker.requestInstalled(request, disclosure: disclosure, scene: scene, validity: validity)
        })
        let review = try await f.prepareRemoval(model)
        XCTAssertTrue(model.canSubmit(review))
        let task = try XCTUnwrap(model.submit(review))
        XCTAssertFalse(model.canSubmit(review))
        guard case .assignment(let value)? = await updates.next(), let assignment = value else {
            task.cancel()
            return XCTFail("Expected originating foreground assignment")
        }
        XCTAssertEqual(assignment.sceneID, origin.sceneID)
        XCTAssertEqual(assignment.request.operationID, review.plan.operationID)
        XCTAssertEqual(assignment.installedDisclosure?.purpose, .submit(.remove, count: 1))
        let before = await owner.counts
        XCTAssertEqual(before.submissions, 0)
        try await broker.submitAnswer(assignment, answer: f.answer(assignment.request))
        await task.value
        let after = await owner.counts
        XCTAssertEqual(after.submissions, 1)
        XCTAssertFalse(model.canSubmit(review))
        XCTAssertNil(model.submit(review))
    }

    func testDismissedOrExpiredReviewCannotSubmitFromLateGesture() async throws {
        let f = try InstalledFixture()
        for expired in [false, true] {
            let owner = InstalledOwner(f)
            let gate = InstalledLatch()
            let clock = InstalledClock()
            let model = f.model(owner, clock: clock, decide: { request, _, _, _ in
                await gate.pause()
                return f.answer(request)
            })
            let review = try await f.prepareRemoval(model)
            let task = try XCTUnwrap(model.submit(review))
            await gate.entered()
            if expired { clock.set(f.deadline.instant) }
            else { model.disappear() }
            await gate.release()
            await task.value
            let calls = await owner.counts
            XCTAssertEqual(calls.submissions, 0)
            if expired { XCTAssertEqual(model.actionIssue, .expired) }
        }
    }

    func testUnknownSubmissionRetainsOriginalOperationAndBlocksRepeat() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f, uncertainSubmission: true)
        let sequence = InstalledSequence()
        let model = f.model(owner, read: { request in
            let revision = await sequence.next()
            return try f.inventory(request, revision: UInt64(revision), slots: [
                f.slot(request, installedOrdinal: revision > 2 ? 8 : 1, observation: TimeInterval(revision)),
                f.slot(request, ordinal: 2, observation: TimeInterval(revision)),
            ])
        })
        let review = try await f.prepareRemoval(model)
        await model.submit(review)?.value
        XCTAssertEqual(model.operations.row(review.plan.operationID)?.commandIssue, .unknown)
        XCTAssertEqual(model.operations.row(review.plan.operationID)?.status, .verifyingSubmission)
        await model.reload()?.value
        let slot = try XCTUnwrap(model.slots.first)
        XCTAssertFalse(model.canPrepare(.remove, slot: slot))
        XCTAssertNil(model.prepare(.remove, for: slot))
        await model.reload()?.value
        let replacement = try XCTUnwrap(model.slots.first)
        XCTAssertEqual(replacement.id, slot.id)
        XCTAssertNotEqual(replacement.identity, slot.identity)
        model.select(replacement)
        XCTAssertTrue(model.operations.blocks([replacement]))
        XCTAssertNil(model.prepare(.remove, for: replacement))
        XCTAssertTrue(model.canPrepare(.remove, slot: try XCTUnwrap(model.slots.last)))
        let calls = await owner.counts
        XCTAssertEqual(calls.submissions, 1)
    }

    func testCommittedSuccessRequiresExactIndependentReadback() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let terminal = try f.completed(plan, from: f.running(plan)).last
        let owner = InstalledOwner(f, installed: terminal)
        let projection = f.progress(owner, result: { try f.removalResult(plan, $0) })
        f.attach(plan, to: projection)
        await projection.observe(plan.operationID)?.value
        let displayed = try XCTUnwrap(projection.row(plan.operationID))
        XCTAssertEqual(displayed.status, .completed)
        XCTAssertEqual(displayed.result?.operation, terminal)
        XCTAssertEqual(displayed.result?.applications.first?.presence, .absent)
        let request = InstalledInventoryRequest(context: f.context, operationID: f.ids.operation(8), deadline: f.deadline)
        XCTAssertTrue(displayed.blocks(try f.slot(request, observation: 3)))
        XCTAssertTrue(displayed.blocks(try f.slot(request, installedOrdinal: 8, observation: 0)))
        XCTAssertFalse(displayed.blocks(try f.slot(request, installedOrdinal: 8, observation: 3)))
    }

    func testFailedOrUnverifiedReadbackNeverReportsSuccessOrClearsRoster() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let terminal = try f.completed(plan, from: f.running(plan)).last
        for fail in [true, false] {
            let owner = InstalledOwner(f, installed: terminal)
            let model = f.model(owner, read: { request in
                try f.inventory(request, slots: [f.slot(request)], operations: [f.reference(plan)])
            }, result: { snapshot in
                if fail { throw f.failure(.persistenceFailure) }
                return try f.removalResult(plan, snapshot, evidence: .claim)
            })
            await model.appear(f.context)?.value
            await model.operations.observe(plan.operationID)?.value
            XCTAssertEqual(model.operations.row(plan.operationID)?.status, .awaitingReadback)
            XCTAssertEqual(model.operations.row(plan.operationID)?.observationIssue, fail ? .storage : .unknown)
            XCTAssertEqual(model.slots.first?.record?.installedApplicationID, try f.record().installedApplicationID)
        }
    }

    func testResultForAnotherOperationCannotBecomeThisSlotsOutcome() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let foreign = try f.removalPlan(ordinal: 8)
        let terminal = try f.completed(plan, from: f.running(plan)).last
        let foreignTerminal = try f.completed(foreign, from: f.running(foreign)).last
        let projection = f.progress(InstalledOwner(f, installed: terminal), result: { _ in
            try f.removalResult(foreign, foreignTerminal)
        })
        f.attach(plan, to: projection)
        await projection.observe(plan.operationID)?.value
        XCTAssertEqual(projection.row(plan.operationID)?.observationIssue, .stale)
        XCTAssertEqual(projection.row(plan.operationID)?.status, .awaitingReadback)
        XCTAssertNil(projection.row(plan.operationID)?.result)
    }

    func testPartialBatchKeepsSeparateResultsAndCannotLookSuccessful() async throws {
        let f = try InstalledFixture()
        let group = try f.groupPlan()
        let partial = try f.recovery(group, partial: true)
        let projection = f.progress(InstalledOwner(f, installed: partial), result: { snapshot in
            try f.groupResult(group, snapshot, partial: true)
        })
        f.attach(group, to: projection)
        await projection.observe(group.operationID)?.value
        let row = try XCTUnwrap(projection.row(group.operationID))
        XCTAssertEqual(row.status, .partial)
        XCTAssertEqual(row.result?.applications.map(\.presence), [.present, .partial])
        XCTAssertFalse(row.confirmed)
    }

    func testGroupSuccessRequiresCommittedEffectEvidenceForEverySlot() async throws {
        let f = try InstalledFixture()
        let plan = try f.groupPlan()
        for missingSubject in [true, false] {
            let success = try f.completed(plan, from: f.running(plan), omitLastSubject: missingSubject).last
            let projection = f.progress(InstalledOwner(f, installed: success), result: { try f.groupResult(plan, $0) })
            f.attach(plan, to: projection)
            await projection.observe(plan.operationID)?.value
            let row = try XCTUnwrap(projection.row(plan.operationID))
            XCTAssertEqual(row.status, missingSubject ? .awaitingReadback : .completed)
            XCTAssertEqual(row.confirmed, !missingSubject)
        }
    }

    func testInstalledSlotAndCommittedProgressDiagnosticsRedactPrivateIdentity() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let terminal = try f.completed(plan, from: f.running(plan)).last
        let model = f.model(InstalledOwner(f, installed: terminal), read: { request in
            try f.inventory(request, slots: [f.slot(request)], operations: [f.reference(plan)])
        }, result: { try f.removalResult(plan, $0) })
        await model.appear(f.context)?.value
        await model.operations.observe(plan.operationID)?.value
        let slot = try XCTUnwrap(model.slots.first)
        let identity = try XCTUnwrap(slot.identity)
        let request = try XCTUnwrap(model.inventory?.request)
        let progress = try XCTUnwrap(model.operations.row(plan.operationID))
        XCTAssertEqual(progress.status, .completed)
        for value in [String(reflecting: slot), String(reflecting: identity),
                      String(reflecting: request), String(reflecting: progress)] {
            XCTAssertTrue(value.contains("<redacted>"))
            XCTAssertFalse(value.contains(identity.key.effectiveBundleID.rawValue))
            XCTAssertFalse(value.contains(plan.operationID.rawValue.uuidString))
        }
    }

    func testChangedSignerInDeviceReadbackCannotConfirmProfileRenewal() async throws {
        let f = try InstalledFixture()
        let plan = try f.groupPlan()
        let success = try f.completed(plan, from: f.running(plan)).last
        let projection = f.progress(InstalledOwner(f, installed: success), result: {
            try f.groupResult(plan, $0, changedSigner: true)
        })
        f.attach(plan, to: projection)
        await projection.observe(plan.operationID)?.value
        XCTAssertEqual(projection.row(plan.operationID)?.status, .awaitingReadback)
        XCTAssertFalse(projection.row(plan.operationID)?.confirmed == true)
    }

    func testCancellationThenCommittedCompletionIsReportedAsAnObservedRace() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let running = try f.running(plan)
        let owner = InstalledOwner(f, installed: running)
        let projection = f.progress(owner, result: { try f.removalResult(plan, $0) })
        f.attach(plan, to: projection)
        await projection.observe(plan.operationID)?.value
        await projection.cancel(plan.operationID)?.value
        XCTAssertEqual(projection.row(plan.operationID)?.status, .cancellationRequested)
        XCTAssertEqual(projection.row(plan.operationID)?.cancellation, .awaitingUninterruptibleCall)
        let updates = try f.completed(plan, from: running, afterCancel: true)
        await owner.deliver(updates)
        await projection.observe(plan.operationID)?.value
        XCTAssertEqual(projection.row(plan.operationID)?.status, .completedAfterCancellation)
        let calls = await owner.counts
        XCTAssertEqual(calls.cancellations, 1)
    }

    func testDisappearingViewDetachesAndNewViewReadsSameDurableOwnerOperation() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let running = try f.running(plan)
        let owner = InstalledOwner(f, installed: running)
        let read: @Sendable (InstalledInventoryRequest) throws -> InstalledInventory = { request in
            try f.inventory(request, slots: [f.slot(request)], operations: [f.reference(plan)])
        }
        let first = f.model(owner, read: read)
        await first.appear(f.context)?.value
        await first.operations.observe(plan.operationID)?.value
        first.disappear()
        let calls = await owner.counts
        XCTAssertEqual(calls.cancellations, 0)
        let updates = try f.completed(plan, from: running)
        await owner.deliver(updates)
        let replacement = f.model(owner, read: read, result: { try f.removalResult(plan, $0) })
        await replacement.appear(f.context)?.value
        await replacement.operations.observe(plan.operationID)?.value
        XCTAssertEqual(replacement.operations.rows.map(\.id), [plan.operationID])
        XCTAssertEqual(replacement.operations.row(plan.operationID)?.status, .completed)
    }

    func testUnrelatedOrOutOfSequenceEventCannotOverwriteCommittedProgress() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let running = try f.running(plan)
        let owner = InstalledOwner(f, installed: running)
        let projection = f.progress(owner)
        f.attach(plan, to: projection)
        await projection.observe(plan.operationID)?.value
        let batch = try f.completed(plan, from: running)
        await owner.setEvents(Array(batch.events.dropFirst()))
        await projection.observe(plan.operationID)?.value
        XCTAssertEqual(projection.row(plan.operationID)?.snapshot, running)
        XCTAssertEqual(projection.row(plan.operationID)?.observationIssue, .stale)
    }

    func testRecoveryReadsOriginalOperationAndRequiresOwnerAuthorityAndConsent() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let snapshot = try f.recovery(plan)
        let probe = InstalledSequence()
        let owner = InstalledOwner(f, installed: snapshot)
        let projection = f.progress(owner, authorize: { plan, request, answer in
            XCTAssertEqual(request.operationID, plan.operationID)
            XCTAssertEqual(request.id.rawValue, plan.id)
            XCTAssertEqual(answer.requestID, request.id)
            XCTAssertEqual(answer.choice, .approve)
            _ = await probe.next()
            return try RecoveryAuthorization(id: f.ids.request(5).rawValue, plan: plan,
                expiresAt: plan.expiresAt, authorizedAt: f.now)
        })
        f.attach(plan, to: projection)
        await projection.observe(plan.operationID)?.value
        XCTAssertEqual(projection.row(plan.operationID)?.status, .recoveryRequired)
        await projection.proposeRecovery(plan.operationID)?.value
        let proposal = try XCTUnwrap(projection.row(plan.operationID)?.recovery)
        XCTAssertEqual(proposal.action, .reconcileEffects)
        let before = await owner.counts
        XCTAssertEqual(before.recoveries, 0)
        await projection.recover(plan.operationID, proposal: proposal)?.value
        let after = await owner.counts
        let authorizations = await probe.value
        XCTAssertEqual(after.recoveries, 1)
        XCTAssertEqual(authorizations, 1)
        XCTAssertNil(projection.recover(plan.operationID, proposal: proposal))
        XCTAssertNil(projection.proposeRecovery(plan.operationID))
    }

    func testRecoveryProposalCannotCrossCommittedRevisionDuringApproval() async throws {
        let f = try InstalledFixture()
        let plan = try f.removalPlan()
        let snapshot = try f.recovery(plan)
        let gate = InstalledLatch()
        let owner = InstalledOwner(f, installed: snapshot)
        let projection = f.progress(owner, decide: { request, _, _, _ in
            await gate.pause()
            return f.answer(request)
        }, authorize: { plan, _, _ in
            try RecoveryAuthorization(id: f.ids.request(5).rawValue, plan: plan,
                expiresAt: plan.expiresAt, authorizedAt: f.now)
        })
        f.attach(plan, to: projection)
        await projection.observe(plan.operationID)?.value
        await projection.proposeRecovery(plan.operationID)?.value
        let proposal = try XCTUnwrap(projection.row(plan.operationID)?.recovery)
        let recover = try XCTUnwrap(projection.recover(plan.operationID, proposal: proposal))
        await gate.entered()
        let advanced = try f.append(.transition(to: .running, evidence: .beginObserveOnlyReconciliation), after: snapshot)
        await owner.deliver(InstalledEventBatch(events: [advanced.event], last: advanced.snapshot))
        await projection.observe(plan.operationID)?.value
        await gate.release()
        await recover.value
        let calls = await owner.counts
        XCTAssertEqual(calls.recoveries, 0)
        XCTAssertEqual(projection.row(plan.operationID)?.commandIssue, .stale)
    }

    #if os(iOS)
    func testNativeInstalledSlotsRenderWithLargeText() async throws {
        let f = try InstalledFixture()
        let owner = InstalledOwner(f)
        let loaded = expectation(description: "owner supplies the installed roster")
        let access = f.access(owner, read: { request in
            let result = try f.inventory(request, slots: [f.slot(request, eligibility: .update)])
            loaded.fulfill()
            return result
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let view = InstalledAppsView(context: f.context, access: access, decide: f.approve(), scene: { f.scene })
        let host = UIHostingController(rootView: NavigationView {
            view.environment(\.sizeCategory, .accessibilityMedium).environment(\.scenePhase, .active)
        })
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await fulfillment(of: [loaded], timeout: 5)
        await Task.yield()
        host.view.layoutIfNeeded()
        XCTAssertTrue(host.view.window === window)
        XCTAssertFalse(host.view.subviews.isEmpty)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Installed slots fixture at large text"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif
}

private actor InstalledSequence {
    private(set) var value = 0
    func next() -> Int { value += 1; return value }
}

private actor InstalledLatch {
    private var waiting: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            paused = continuation
            waiting?.resume()
            waiting = nil
        }
    }

    func entered() async {
        if paused != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        paused?.resume()
        paused = nil
    }
}

private final class InstalledClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 1_000)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: MonotonicInstant) { lock.withLock { instant = value } }
}

private struct InstalledEventBatch: Sendable {
    let events: [CommittedOperationEvent]
    let last: OperationSnapshot
}

private actor InstalledOwner: AppManagementPort {
    struct Calls: Sendable {
        var submissions = 0
        var cancellations = 0
        var recoveries = 0
    }

    private let fixture: InstalledFixture
    private let substituteRelease: Bool
    private let substituteSigner: Bool
    private let uncertainSubmission: Bool
    private var snapshots: [OperationID: OperationSnapshot] = [:]
    private var history: [CommittedOperationEvent] = []
    private(set) var counts = Calls()

    init(_ fixture: InstalledFixture, installed: OperationSnapshot? = nil, substituteRelease: Bool = false,
         substituteSigner: Bool = false, uncertainSubmission: Bool = false) {
        self.fixture = fixture
        self.substituteRelease = substituteRelease
        self.substituteSigner = substituteSigner
        self.uncertainSubmission = uncertainSubmission
        if let installed { snapshots[installed.operationID] = installed }
    }

    func deliver(_ batch: InstalledEventBatch) {
        snapshots[batch.last.operationID] = batch.last
        history += batch.events
    }

    func setEvents(_ events: [CommittedOperationEvent]) { history = events }

    func prepare(_ command: AppCommand, context: SelectionContext) async throws -> AppPlan {
        try fixture.plan(command, selection: context, ordinal: 1, substituteRelease: substituteRelease,
            substituteSigner: substituteSigner)
    }

    func submit(_ plan: AppPlan, idempotencyKey: RequestID) async throws -> OperationHandle {
        counts.submissions += 1
        guard idempotencyKey == plan.operationPlan.requestID else { throw InstalledPresentationIssue.invalid }
        if uncertainSubmission { throw fixture.failure(.unknownOutcome, certainty: .unknown) }
        let running = try fixture.running(plan)
        snapshots[plan.operationID] = running
        return OperationHandle(operationID: plan.operationID, cursor: running.revision)
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        guard let snapshot = snapshots[id] else { throw InstalledPresentationIssue.unavailable }
        return snapshot
    }

    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        let eligible = history.filter { $0.operationID == id && $0.committedRevision.rawValue > after.rawValue }
        return AsyncThrowingStream { stream in
            for event in eligible { stream.yield(event) }
            stream.finish()
        }
    }

    func cancel(_ id: OperationID) async throws -> CancelDisposition {
        _ = try await snapshot(id)
        counts.cancellations += 1
        return .awaitingUninterruptibleCall
    }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        let snapshot = try await snapshot(id)
        return try RecoveryPlan(id: fixture.ids.request(4).rawValue, snapshot: snapshot, currentScope: snapshot.scope,
            currentGenerations: snapshot.generations, action: .reconcileEffects,
            effectIDs: Set(snapshot.effects.filter(\.isUnresolved).map(\.intent.effectID)),
            expiresAt: fixture.deadline, issuedAt: fixture.now)
    }

    func recover(_ plan: RecoveryPlan, authorization: RecoveryAuthorization) async throws -> OperationHandle {
        let snapshot = try await snapshot(plan.operationID)
        try authorization.validate(plan: plan, snapshot: snapshot, currentScope: snapshot.scope,
            currentGenerations: snapshot.generations, at: fixture.now)
        counts.recoveries += 1
        return OperationHandle(operationID: plan.operationID, cursor: snapshot.revision)
    }
}

private struct InstalledFixture: Sendable {
    enum Eligibility { case removal, update, refreshOnly, resign }
    let ids = DeterministicTestIdentifiers(namespace: 99)
    let context: InstalledAppsContext
    let scene = IdentityDecisionScene(sceneID: ScenePresentationID(), registration: SceneRegistrationIdentity(generation: 1), activitySequence: 1)
    let now = MonotonicInstant(uptimeNanoseconds: 1_000)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 5_000))
    let wall = Date(timeIntervalSince1970: 1_700_012_000)
    let team = AppleTeamID(rawValue: "TEAM123456")
    let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), session: SessionGeneration(rawValue: 2),
        team: TeamGeneration(rawValue: 3), device: DeviceGeneration(rawValue: 4))
    let source = SourceID(rawValue: UUID())

    init() throws {
        let ids = DeterministicTestIdentifiers(namespace: 99)
        let scope = try Scope(installationID: ids.installation(), accountID: ids.account(), teamID: team, deviceID: ids.device())
        context = try InstalledAppsContext(scope: scope, configurationRevision: ConfigurationRevision(rawValue: 7), generations: generations)
    }

    func makeContext(accountOrdinal: UInt32) throws -> InstalledAppsContext {
        let scope = try Scope(installationID: ids.installation(), accountID: ids.account(accountOrdinal), teamID: team, deviceID: ids.device())
        return try InstalledAppsContext(scope: scope, configurationRevision: context.configurationRevision, generations: generations)
    }

    private var teamKey: AccountTeamKey { AccountTeamKey(accountID: ids.account(), appleTeamID: team) }

    func identity(_ alternate: Bool = false) throws -> IdentitySelection {
        let signingKey = SigningIdentityKey(certificateID: CertificateID(digest: try digest(alternate ? 4 : 3)),
            keyID: KeyID(rawValue: ids.effect(alternate ? 4 : 3).rawValue),
            publicKeyFingerprint: PublicKeyFingerprint(digest: try digest(9)), accountTeam: teamKey)
        return try IdentitySelection(identityID: IdentityID(rawValue: ids.operation(alternate ? 4 : 3).rawValue),
            signingKey: signingKey, keyOwner: .team(teamKey),
            keyGenerations: ContextGenerations(account: generations.account, team: generations.team),
            policy: IdentityPolicy(use: .appleService, requiresTrustedIssuer: false,
                requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
    }

    func record(_ ordinal: UInt8 = 1, installedOrdinal: UInt8? = nil, device: DeviceID? = nil,
                revision: UInt64 = 4, changedSigner: Bool = false) throws -> InstalledApplicationRecord {
        let device = device ?? ids.device()
        let key = InstalledApplicationKey(deviceID: device, effectiveBundleID: EffectiveBundleID(rawValue: "org.example.installed\(ordinal)"))
        let scope = try Scope(installationID: ids.installation(), accountID: ids.account(), teamID: team, deviceID: device,
            appID: .installed(key), sourceID: source)
        let signer = try identity(changedSigner)
        let target = try BundleRelativePath(rawValue: "Payload/Fixture\(ordinal).app")
        let original = OriginalBundleID(rawValue: "org.example.catalog\(ordinal)")
        let widget = try InstalledExtensionRecord(path: BundleRelativePath(rawValue: target.rawValue + "/PlugIns/Widget.appex"),
            parentPath: target, originalBundleID: OriginalBundleID(rawValue: original.rawValue + ".widget"),
            effectiveBundleID: EffectiveBundleID(rawValue: key.effectiveBundleID.rawValue + ".widget"))
        let artifact = try self.artifact(ordinal)
        return try InstalledApplicationRecord(installedApplicationID: InstalledAppID(rawValue: ids.operation(UInt32(installedOrdinal ?? ordinal) + 10).rawValue),
            key: key, revision: InstalledApplicationRevision(rawValue: revision), scope: scope, mainBundlePath: target,
            originalMainBundleID: original, extensions: [widget], releaseID: ReleaseID(rawValue: ids.effect(42).rawValue),
            artifactID: artifact.id, manifestID: artifact.manifestID,
            signer: InstalledSignerReference(identityID: signer.identityID, signingKey: signer.signingKey),
            profileBindings: [], version: "1.2.3", build: "42", installedAt: wall.addingTimeInterval(-100),
            expiresAt: wall.addingTimeInterval(400), activity: .active, evidence: RedactedEvidence(level: .independentlyObserved))
    }

    func inventory(_ request: InstalledInventoryRequest, revision: UInt64 = 1, slots: [InstalledSlot],
                   order: [InstalledApplicationKey] = [], operations: [InstalledOperationReference] = []) -> InstalledInventory {
        InstalledInventory(request: request, revision: revision, slots: slots, refreshOrder: order, operations: operations)
    }

    func slot(_ request: InstalledInventoryRequest, ordinal: UInt8 = 1, installedOrdinal: UInt8? = nil, device: DeviceID? = nil,
              observation: TimeInterval = 0, eligibility: Eligibility = .removal, foreignRelease: Bool = false,
              evidence: EvidenceLevel = .independentlyObserved) throws -> InstalledSlot {
        let record = try self.record(ordinal, installedOrdinal: installedOrdinal, device: device)
        let state = try AppInstalledStateSnapshot(operationID: request.operationID, scope: record.scope,
            generations: request.context.generations, key: record.key, presence: .present, currentRecord: record,
            lastKnownGoodRecord: record, observedAt: wall.addingTimeInterval(observation), evidence: RedactedEvidence(level: evidence))
        let targets = [InstalledTargetExpiry(bundle: record.key.effectiveBundleID, profile: nil, expiresAt: record.expiresAt)]
            + record.extensions.map { InstalledTargetExpiry(bundle: $0.effectiveBundleID, profile: nil, expiresAt: wall.addingTimeInterval(220)) }
        let offer: InstalledUpdateOffer?
        let offers: [InstalledAction: InstalledOffer]
        switch eligibility {
        case .update:
            offer = try InstalledUpdateOffer(release: release(record, foreign: foreignRelease), isSelfUpdate: false,
                permissionChanges: [InstalledPermissionChange(bundle: record.key.effectiveBundleID,
                    added: [CatalogText("Photo access")], removed: [])])
            offers = [.update: .available]
        case .removal:
            offer = nil
            offers = [.remove: .available]
        case .refreshOnly:
            offer = nil
            offers = [.profileRefresh: .available, .fullResign: .blocked(.missingPayload)]
        case .resign:
            offer = nil
            offers = [.fullResign: .available]
        }
        let payload: ArtifactRef? = eligibility == .resign ? try artifact(ordinal) : nil
        return try InstalledSlot(name: CatalogText(ordinal == 1 ? "Fixture Editor" : "Fixture Reader"), state: state,
            targets: targets, offers: offers, update: offer, retainedArtifact: payload)
    }

    private func release(_ record: InstalledApplicationRecord, foreign: Bool = false, substitute: Bool = false) throws -> ReleaseDescriptor {
        let sourceID = foreign ? SourceID(rawValue: ids.request(9).rawValue) : source
        let key = SourceApplicationKey(sourceID: sourceID, originalBundleID: record.originalMainBundleID)
        return try ReleaseDescriptor(id: ReleaseID(rawValue: ids.effect(substitute ? 61 : 50).rawValue),
            sourceAppID: SourceAppID(rawValue: ids.operation(40).rawValue), sourceApplication: key,
            track: ReleaseTrackID(rawValue: "stable"), version: ReleaseVersion(rawValue: "1.3.0"), build: ReleaseBuild(rawValue: "43"),
            platform: ReleasePlatformID(rawValue: "ios"), descriptorDigest: ArtifactDescriptorDigest(digest: digest(5)),
            catalogRevision: CatalogRevision(sourceID: sourceID, revision: 3, sourceGeneration: SourceGeneration(rawValue: 1), corpusDigest: digest(6)),
            artifactURL: XCTUnwrap(URL(string: "https://fixture.invalid/release.ipa")),
            contentDigest: ArtifactContentDigest(digest: digest(17)), expectedByteCount: 128,
            operatingSystems: CatalogOSRange(minimum: CatalogOSVersion("15.0")), feedOrder: 1)
    }

    private func artifact(_ ordinal: UInt8) throws -> ArtifactRef {
        let id = ArtifactID(digest: ArtifactContentDigest(digest: try digest(16 + ordinal)), kind: ArtifactKindID(rawValue: "ipa"))
        return try ArtifactRef(id: id, byteCount: 128, manifestID: ManifestID(digest: digest(32 + ordinal)),
            storageReferenceID: ids.request(UInt32(ordinal) + 50).rawValue)
    }

    private func manifest(_ record: InstalledApplicationRecord, artifact: ArtifactRef) throws -> BundleManifest {
        let root = try ManifestTarget(path: record.mainBundlePath, kind: .mainApplication,
            originalBundleID: record.originalMainBundleID,
            executablePath: BundleRelativePath(rawValue: record.mainBundlePath.rawValue + "/Fixture"),
            executableDigest: digest(20), infoPlistDigest: digest(21), byteCount: 32)
        return try BundleManifest(id: XCTUnwrap(artifact.manifestID), artifactID: artifact.id, revision: 1,
            originalMainBundleID: record.originalMainBundleID, targets: [root],
            platform: ReleasePlatformID(rawValue: "ios"), expandedByteCount: 128)
    }

    private func provision(_ selection: SelectionContext, operation: OperationIdentity, context: FrozenContext,
                           for record: InstalledApplicationRecord, alternateSigner: Bool) throws -> ProvisionPlan {
        let identity = try self.identity(alternateSigner)
        let owner = try AccountTeamScope(scope: selection.scope, generations: selection.generations)
        let certificate = try CertificateMetadata(certificateID: identity.signingKey.certificateID,
            publicKeyFingerprint: identity.signingKey.publicKeyFingerprint,
            subject: CertificateDistinguishedName(rawValue: "CN=Synthetic Installed Fixture"),
            issuer: CertificateDistinguishedName(rawValue: "CN=Synthetic Issuer"), teamClaim: teamKey,
            remoteCertificateID: AppleResourceID(rawValue: "certificate-fixture"),
            validity: CertificateValidity(notBefore: wall.addingTimeInterval(-100), notAfter: wall.addingTimeInterval(1_000)),
            issuerTrust: .trusted, revocation: CertificateRevocationEvidence(status: .good,
                evidenceLevel: .serviceAcknowledged, observedAt: wall))
        let report = try IdentityReport(identityID: identity.identityID, signingKey: identity.signingKey,
            keyOwner: identity.keyOwner, scope: owner.scope, generations: identity.keyGenerations,
            revision: IdentityRevision(rawValue: 1), lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .none, profileIDs: []), observedAt: wall)
        let deviceID = try PortalDeviceIdentifier(rawValue: "00008110-1234567890123456")
        let descriptor = try PortalDeviceDescriptor(key: PortalResourceKey(accountTeam: teamKey, kind: .device, resourceID: "device-fixture"),
            identifier: deviceID, displayName: PortalDisplayName(rawValue: "Fixture device"),
            status: .enabled, version: .server(PortalResourceRevision(rawValue: "device-r1")))
        let page = try PortalSnapshot(scope: owner, kind: .device, revision: PortalSnapshotRevision(rawValue: 1),
            page: PortalPageRequest(limit: 10), resources: [.device(descriptor)], fetchedAt: wall)
        let entitlements = try ProvisioningEntitlements(entries: [])
        let main = try BundleTarget(path: record.mainBundlePath, kind: .application, originalBundleID: record.originalMainBundleID,
            effectiveBundleID: record.key.effectiveBundleID, entitlements: entitlements)
        let extensions = try record.extensions.map {
            try BundleTarget(path: $0.path, kind: .appExtension, parentPath: $0.parentPath, originalBundleID: $0.originalBundleID,
                effectiveBundleID: $0.effectiveBundleID, entitlements: entitlements)
        }
        let request = try ProvisionRequest(scope: owner, expectedDevice: deviceID, identity: identity, identityReport: report,
            targetGraph: [main] + extensions, portalSnapshots: [page], operation: operation, context: context, deadline: selection.deadline)
        return try ProvisionPlan(authorization: BundleAuthorizationPlan(request: request, planRevision: ProfilePlanDigest(digest: digest(22))),
            profileSources: request.targetGraph.map { ProfilePlanEntry(targetPath: $0.path, source: .acquireNew) })
    }

    func plan(_ command: AppCommand, selection: SelectionContext, ordinal: UInt32, substituteRelease: Bool = false,
              substituteSigner: Bool = false) throws -> AppPlan {
        let records = try selection.expectedInstalledRevisions.map { binding in
            guard let ordinal = UInt8(binding.key.effectiveBundleID.rawValue.suffix(1)) else { throw InstalledPresentationIssue.invalid }
            return try record(ordinal)
        }
        let first = try XCTUnwrap(records.first)
        let frozen = try FrozenContext(operationID: ids.operation(ordinal), scope: selection.scope,
            configurationRevision: selection.configurationRevision, generations: selection.generations,
            deadline: OperationDeadline(instant: wall.addingTimeInterval(1_000)), interactionPolicy: .foreground)
        let op = try OperationPlan(kind: command.operationKind, context: frozen, requestID: ids.request(ordinal),
            version: OperationPlanVersion(revision: 1, digest: digest(23)), deadline: selection.deadline)
        let attempt = ids.attempt(ordinal)
        let identity = OperationIdentity(operationID: op.operationID, attemptID: attempt, requestID: op.requestID)
        let capabilities: [DeviceCapability]
        let payload: ArtifactRef?
        let manifest: BundleManifest?
        let provision: ProvisionPlan?
        let acquisition: AcquisitionSpec?
        switch command {
        case .remove:
            capabilities = [.appRemove, .installedAppQuery]
            payload = nil
            manifest = nil
            provision = nil
            acquisition = nil
        case .profileRefresh:
            capabilities = [.profileList, .profileInstall]
            payload = nil
            manifest = nil
            provision = try self.provision(selection, operation: identity, context: frozen, for: first, alternateSigner: substituteSigner)
            acquisition = nil
        default:
            capabilities = [.artifactTransfer, .installedAppQuery, .ipaInstall]
            let input = try artifact(1)
            payload = input
            manifest = try self.manifest(first, artifact: input)
            provision = try self.provision(selection, operation: identity, context: frozen, for: first, alternateSigner: substituteSigner)
            if command == .update || command == .selfUpdate {
                let release = try self.release(first, substitute: substituteRelease)
                acquisition = try AcquisitionSpec(download: DownloadIdentity(downloadID: DownloadID(rawValue: ids.observation(9).rawValue),
                    requestFingerprint: DownloadRequestFingerprint(digest: digest(27))), operation: identity,
                    scope: selection.scope, generations: selection.generations, source: .remote(release.artifactURL),
                    expectedDigest: release.contentDigest, expectedByteCount: release.expectedByteCount,
                    releaseID: release.id, deadline: selection.deadline)
            } else { acquisition = nil }
        }
        let expected = try records.map { item in
            try InstalledApplicationExpectation(installedApplicationID: item.installedApplicationID, key: item.key, revision: item.revision,
                originalMainBundleID: item.originalMainBundleID, signer: item.signer, extensionBundleIDs: item.extensions.map(\.effectiveBundleID))
        }
        let device = try XCTUnwrap(selection.scope.deviceID)
        let backend = try DeviceBackendRevision(identifier: "synthetic", revision: "r1")
        let key = try CapabilityKey(backend: backend, artifactDigest: digest(29), osBuild: "fixture-build", deviceFamily: "iPhone",
            protocolKind: .lockdown, route: .usb, service: DeviceServiceID(rawValue: "fixture-service"), featureVariant: "synthetic")
        let qualified = try capabilities.map {
            try CapabilitySnapshot(target: device, capability: $0, key: key, status: .qualified(ids.observation(1)),
                generations: selection.generations, observedAt: now, expiresAt: deadline.instant)
        }
        return try AppPlan(command: command, selection: selection, operationPlan: op, attemptID: attempt,
            expectedInstalledApplications: expected, capabilitySnapshots: qualified, acquisition: acquisition,
            inputArtifact: payload, manifest: manifest, provisionPlan: provision, issuedAt: now)
    }

    private func selection(_ records: [InstalledApplicationRecord]) throws -> SelectionContext {
        let scope = records.count == 1 ? try XCTUnwrap(records.first).scope : context.scope
        return try SelectionContext(scope: scope, selectedApplications: records.map {
            .installed(id: $0.installedApplicationID, key: $0.key, revision: $0.revision)
        }, configurationRevision: context.configurationRevision, generations: generations, interactionPolicy: .foreground, deadline: deadline)
    }

    func removalPlan(ordinal: UInt32 = 1) throws -> AppPlan {
        try plan(.remove, selection: selection([record()]), ordinal: ordinal)
    }

    func groupPlan() throws -> AppPlan {
        try plan(.profileRefresh(trigger: TriggerID(rawValue: ids.effect(41).rawValue)),
            selection: selection([record(), record(2)]), ordinal: 1)
    }

    func running(_ app: AppPlan) throws -> OperationSnapshot {
        let initial = try OperationSnapshot(plan: app.operationPlan, attemptID: app.attemptID)
        let queued = try append(.transition(to: .queued, evidence: .planAdmitted(OperationPlanAdmissionEvidence(requestID: app.operationPlan.requestID,
            version: app.operationPlan.version, disposition: .accepted, at: now))), after: initial).snapshot
        return try append(.transition(to: .running, evidence: .readiness(OperationReadinessEvidence(dependencies: .satisfied,
            conflictLock: .satisfied, preconditions: .satisfied, currentGenerations: app.selection.generations, at: now))), after: queued).snapshot
    }

    func append(_ payload: OperationEventPayload, after snapshot: OperationSnapshot) throws
        -> (event: CommittedOperationEvent, snapshot: OperationSnapshot) {
        let event = OperationEvent(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
            expectedRevision: snapshot.revision, payload: payload)
        let next = try OperationReducer().reduce(snapshot, event)
        return (try CommittedOperationEvent(before: snapshot, event: event, committedSnapshot: next), next)
    }

    private func beginEffect(_ app: AppPlan, after snapshot: OperationSnapshot, omitLastSubject: Bool = false) throws
        -> (OperationEffectIntent, InstalledEventBatch) {
        let keys = app.expectedInstalledApplications.map(\.key)
        let subjects = (omitLastSubject ? Array(keys.dropLast()) : keys).map(EvidenceSubjectID.installedApplication)
        let effect = OperationEffectIntent(operationID: app.operationID, effectID: ids.effect(1), attemptID: app.attemptID,
            planVersion: snapshot.plan.version, kind: app.command == .remove ? .deviceRemove : .profileMutation,
            scope: snapshot.scope, generations: snapshot.generations, subjectIDs: subjects, deadline: deadline, requiresObservation: true)
        let intended = try append(.effectIntended(effect, at: now), after: snapshot)
        let sent = try append(.effectSubmitted(effectID: effect.effectID, attemptID: app.attemptID, at: now), after: intended.snapshot)
        return (effect, InstalledEventBatch(events: [intended.event, sent.event], last: sent.snapshot))
    }

    private func receipt(_ effect: OperationEffectIntent, certainty: EffectCertainty) -> EffectReceipt {
        EffectReceipt(operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
            generations: effect.generations, subjectIDs: effect.subjectIDs, recordedAt: wall,
            certainty: certainty, evidence: RedactedEvidence(level: .serviceAcknowledged))
    }

    func completed(_ app: AppPlan, from base: OperationSnapshot, afterCancel: Bool = false,
                   omitLastSubject: Bool = false) throws -> InstalledEventBatch {
        let (effect, first) = try beginEffect(app, after: base, omitLastSubject: omitLastSubject)
        var events = first.events
        var last = first.last
        if afterCancel {
            let cancellation = try append(.transition(to: .cancelling, evidence: .cancellationRequested), after: last)
            events.append(cancellation.event)
            last = cancellation.snapshot
        }
        let response = try append(.effectAcknowledged(receipt(effect, certainty: .confirmed), attemptID: app.attemptID), after: last)
        let observation = Observation(id: ids.observation(3), operationID: effect.operationID, effectID: effect.effectID,
            scope: effect.scope, generations: effect.generations, subjectIDs: effect.subjectIDs,
            observedAt: wall, evidence: RedactedEvidence(level: .independentlyObserved))
        let observed = try append(.effectObserved(observation, attemptID: app.attemptID), after: response.snapshot)
        let commit = try OperationCommitReceipt(operationID: app.operationID, attemptID: app.attemptID, planVersion: app.operationPlan.version,
            observedEffectIDs: [effect.effectID], outcomeDigest: digest(30), committedAt: wall)
        let completed = try append(.transition(to: .succeeded, evidence: .committed(commit, at: now)), after: observed.snapshot)
        return InstalledEventBatch(events: events + [response.event, observed.event, completed.event], last: completed.snapshot)
    }

    func recovery(_ app: AppPlan, partial: Bool = false) throws -> OperationSnapshot {
        let (effect, first) = try beginEffect(app, after: running(app))
        let uncertain: OperationSnapshot
        if partial {
            uncertain = try append(.effectAcknowledged(receipt(effect, certainty: .partial), attemptID: app.attemptID), after: first.last).snapshot
        } else {
            uncertain = try append(.effectMarkedUnknown(effectID: effect.effectID, attemptID: app.attemptID), after: first.last).snapshot
        }
        return try append(.transition(to: .recoveryRequired, evidence: .uncertainOutcome(partial ? .partialEffect : .effectOutcomeUnknown)),
            after: uncertain).snapshot
    }

    func removalResult(_ plan: AppPlan, _ snapshot: OperationSnapshot, evidence: EvidenceLevel = .independentlyObserved) throws -> AppOperationResult {
        let previous = try record()
        let app = try AppInstalledStateSnapshot(operationID: snapshot.operationID, scope: snapshot.scope, generations: snapshot.generations,
            key: previous.key, presence: .absent, currentRecord: nil, lastKnownGoodRecord: previous,
            observedAt: wall, evidence: RedactedEvidence(level: evidence))
        return try AppOperationResult(plan: plan, operation: snapshot, applications: [app], effectReceipts: snapshot.effects.compactMap(\.receipt))
    }

    func groupResult(_ plan: AppPlan, _ snapshot: OperationSnapshot, partial: Bool = false,
                     changedSigner: Bool = false) throws -> AppOperationResult {
        let apps = try (1...2).map { ordinal in
            let previous = try record(UInt8(ordinal))
            let unknown = partial && ordinal == 2
            let current = unknown ? nil : try record(UInt8(ordinal), revision: 5, changedSigner: changedSigner && ordinal == 1)
            return try AppInstalledStateSnapshot(operationID: snapshot.operationID, scope: snapshot.scope, generations: snapshot.generations,
                key: previous.key, presence: unknown ? .partial : .present, currentRecord: current,
                lastKnownGoodRecord: previous, observedAt: wall, evidence: RedactedEvidence(level: .independentlyObserved))
        }
        return try AppOperationResult(plan: plan, operation: snapshot, applications: apps, effectReceipts: snapshot.effects.compactMap(\.receipt))
    }

    func reference(_ plan: AppPlan) -> InstalledOperationReference {
        InstalledOperationReference(plan: plan, handle: OperationHandle(operationID: plan.operationID, cursor: EventSequence(rawValue: 0)))
    }

    func failure(_ code: FailureCode, phase: FailurePhase = .observing, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: FailureClassification(domain: .application, code: code, phase: phase,
            retry: .never, effectCertainty: certainty, recoveryAction: .none), scope: context.scope)
    }

    func answer(_ request: DecisionRequest) -> DecisionAnswer {
        DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: .approve)
    }

    func approve() -> InstalledOperationDecision { { request, _, _, _ in answer(request) } }

    func access(_ owner: InstalledOwner, clock: InstalledClock = InstalledClock(),
                read: (@Sendable (InstalledInventoryRequest) async throws -> InstalledInventory)? = nil,
                result: @escaping @Sendable (OperationSnapshot) async throws -> AppOperationResult = { _ in throw InstalledPresentationIssue.unavailable },
                authorize: (@Sendable (RecoveryPlan, DecisionRequest, DecisionAnswer) async throws -> RecoveryAuthorization)? = nil) -> InstalledAppsAccess {
        InstalledAppsAccess(owner: owner, clock: clock, deadline: { deadline }, read: read ?? { request in
            try inventory(request, slots: [slot(request)])
        }, readResult: result, authorizeRecovery: authorize)
    }

    @MainActor
    func model(_ owner: InstalledOwner, clock: InstalledClock = InstalledClock(), decide: InstalledOperationDecision? = nil,
               read: (@Sendable (InstalledInventoryRequest) async throws -> InstalledInventory)? = nil,
               result: @escaping @Sendable (OperationSnapshot) async throws -> AppOperationResult = { _ in throw InstalledPresentationIssue.unavailable }) -> InstalledAppsModel {
        InstalledAppsModel(access: access(owner, clock: clock, read: read, result: result), decide: decide ?? approve(), scene: { scene })
    }

    @MainActor
    func progress(_ owner: InstalledOwner, decide: InstalledOperationDecision? = nil,
                  result: @escaping @Sendable (OperationSnapshot) async throws -> AppOperationResult = { _ in throw InstalledPresentationIssue.unavailable },
                  authorize: (@Sendable (RecoveryPlan, DecisionRequest, DecisionAnswer) async throws -> RecoveryAuthorization)? = nil) -> InstalledOperationsModel {
        InstalledOperationsModel(access: access(owner, result: result, authorize: authorize), scene: { scene }, decide: decide ?? approve())
    }

    @MainActor
    func attach(_ plan: AppPlan, to progress: InstalledOperationsModel) {
        progress.appear(context)
        progress.attach([reference(plan)], slots: [])
    }

    @MainActor
    func prepareRemoval(_ model: InstalledAppsModel) async throws -> InstalledActionReview {
        await model.appear(context)?.value
        let slot = try XCTUnwrap(model.slots.first)
        model.select(slot)
        await model.prepare(.remove, for: slot)?.value
        return try XCTUnwrap(model.review)
    }

    private func digest(_ value: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: value, count: 32))
    }
}
