@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0019Tests: XCTestCase {
    func testManualRenewalKeepsExecutableIdentityAndCommitsOnlyExactProfileReadbacks() async throws {
        try await withManualRefresh { f in
            let result = try await f.workflow().execute(f.request)
            guard case .renewed(let event, let state, let confirmations) = result else {
                return XCTFail("Expected same-signer profile-only renewal")
            }
            let terminal = try XCTUnwrap(event.terminalSnapshot)
            XCTAssertEqual(terminal.state, .succeeded)
            XCTAssertEqual(terminal.plan, f.request.plan.operationPlan)
            XCTAssertEqual(terminal.attemptID, f.request.plan.attemptID)
            XCTAssertTrue(terminal.effects.allSatisfy {
                $0.intent.kind == .profileMutation && $0.status == .observed && $0.certainty == .confirmed
            })
            XCTAssertEqual(terminal.effects.count, f.material.targets.count)
            let current = try XCTUnwrap(state.currentRecord)
            XCTAssertEqual(state.lastKnownGoodRecord, f.before)
            XCTAssertEqual(current.key, f.before.key)
            XCTAssertEqual(current.installedApplicationID, f.before.installedApplicationID)
            XCTAssertEqual(current.revision.rawValue, f.before.revision.rawValue + 1)
            XCTAssertEqual(current.signer, f.before.signer)
            XCTAssertEqual(current.artifactID, f.before.artifactID)
            XCTAssertEqual(current.manifestID, f.before.manifestID)
            XCTAssertEqual(current.version, f.before.version)
            XCTAssertEqual(current.build, f.before.build)
            XCTAssertEqual(current.installedAt, f.before.installedAt)
            XCTAssertEqual(current.lastRefreshAt, InstallMaterialFixture.wall)
            XCTAssertEqual(current.expiresAt, f.material.profiles[0].expiresAt)
            XCTAssertEqual(confirmations.count, f.material.targets.count)
            for (target, profile) in zip(f.material.targets, f.material.profiles) {
                let proof = try XCTUnwrap(confirmations.first { $0.binding.target == target })
                XCTAssertEqual(proof.binding.profileUUID, profile.profileUUID)
                XCTAssertEqual(proof.binding.certificateID, f.before.signer?.signingKey.certificateID)
                XCTAssertEqual(proof.observation.evidence.actualDigest, profile.profileID.digest)
                XCTAssertEqual(current.profileBindings.first { $0.target.path == target.path }, proof.binding)
            }
            let validation = try XCTUnwrap(f.events.firstIndex(of: "certificate-status"))
            let started = try XCTUnwrap(f.events.firstIndex(of: "renewal-start"))
            let prepared = try XCTUnwrap(f.events.firstIndex(of: "profile-prepare"))
            XCTAssertLessThan(validation, started)
            XCTAssertLessThan(started, prepared)
            XCTAssertEqual(f.events.filter { $0 == "profile-readback" }.count, 3)
            XCTAssertFalse(f.events.contains("repair-plan"))
            XCTAssertFalse(f.events.contains("unexpected-identity-effect"))
            XCTAssertEqual(Set(f.runtime.drainedLeases).count, 3)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.material.schema) else { return XCTFail("Reopen failed") }
            let saved = try await f.read()
            let reopened = try await f.journal()
            XCTAssertEqual(saved, current)
            XCTAssertEqual(reopened, terminal)
        }
    }

    func testDifferentSignerOffersIndependentFullResignForTheSameInstalledSlot() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let workflow = f.workflow()
            let offer = try await offered(workflow, fixture: f)
            XCTAssertEqual(offer.command, .fullResign)
            XCTAssertEqual(offer.target.key, f.before.key)
            XCTAssertEqual(offer.target.revision, f.before.revision)
            try await assertRefusedWithoutMutation(f)
            let selected = try await workflow.selectRepair(offer, answer: answer(offer, .approve))
            let plan = try XCTUnwrap(selected)
            XCTAssertEqual(plan, f.repairPlan)
            XCTAssertEqual(plan.selection, f.request.plan.selection)
            XCTAssertEqual(plan.expectedInstalledApplications, f.request.plan.expectedInstalledApplications)
            XCTAssertNotEqual(plan.operationID, f.request.plan.operationID)
            XCTAssertNotEqual(plan.attemptID, f.request.plan.attemptID)
            XCTAssertNotEqual(plan.operationPlan.requestID, f.request.plan.operationPlan.requestID)
            try await assertRefusedWithoutMutation(f)
            // The chosen plan can take the existing M17 slot lock as its own operation.
            let started = try await SourcePipelineFixture.start(plan.operationPlan, plan.identity, f: f.material, repo: f.repository)
            XCTAssertEqual(started.plan.kind, .fullResign)
            XCTAssertTrue(started.effects.isEmpty)
            let installed = try await f.read()
            XCTAssertEqual(installed, f.before)
        }
    }

    func testDecliningFullResignDoesNotAdmitEitherOperationAndConsumesOffer() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let workflow = f.workflow()
            let offer = try await offered(workflow, fixture: f)
            let declined = try await workflow.selectRepair(offer, answer: answer(offer, .reject))
            XCTAssertNil(declined)
            do {
                _ = try await workflow.selectRepair(offer, answer: answer(offer, .approve))
                XCTFail("A declined offer was accepted")
            } catch { XCTAssertEqual((error as? Failure)?.code, .userRejected) }
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testUnavailableRepairKeepsTheOriginalChangedSignerReason() async throws {
        try await withManualRefresh(.changedSigner) { f in
            for workflow in [f.workflow(repair: false), f.workflow(planner: { _ in nil })] {
                guard case .blocked(.signerChanged, repair: .unavailable) = try await workflow.execute(f.request) else {
                    return XCTFail("Unavailable repair changed the refusal")
                }
            }
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testMalformedRepairCannotReuseTheRefusedPlanOrDisclosePlannerErrors() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let workflow = f.workflow(planner: { _ in f.request.plan })
            guard case .blocked(.signerChanged, repair: .failed(let issue)) = try await workflow.execute(f.request) else {
                return XCTFail("The refresh plan was offered as a full resign")
            }
            XCTAssertEqual(issue.code, .staleGeneration)
            let broken = f.workflow(planner: { _ in throw NSError(domain: "private-refresh-planner", code: 91) })
            let response = try await broken.execute(f.request)
            guard case .blocked(.signerChanged, repair: .failed(let failure)) = response else { return XCTFail() }
            XCTAssertEqual(failure.code, .backendFailure)
            XCTAssertEqual(failure.operationID, f.request.plan.operationID)
            for diagnostic in [String(describing: failure), String(reflecting: failure), String(reflecting: response)] {
                XCTAssertFalse(diagnostic.contains("private-refresh-planner"))
            }
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testRepairChoiceRejectsANewSelectionAfterTheOffer() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let workflow = f.workflow()
            let offer = try await offered(workflow, fixture: f)
            f.runtime.changeSelection()
            do {
                _ = try await workflow.selectRepair(offer, answer: answer(offer, .approve))
                XCTFail("A stale selection authorized a plan")
            } catch { XCTAssertEqual((error as? Failure)?.code, .staleGeneration) }
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testWrongDecisionBindingCannotSelectARepairPlan() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let workflow = f.workflow()
            let offer = try await offered(workflow, fixture: f)
            let wrong = DecisionAnswer(requestID: offer.decision.id, operationID: offer.decision.operationID,
                attemptID: .init(UUID()), generations: offer.decision.generations, choice: .approve)
            do {
                _ = try await workflow.selectRepair(offer, answer: wrong)
                XCTFail("Foreign attempt was accepted")
            } catch { XCTAssertEqual((error as? Failure)?.code, .staleGeneration) }
            let declined = try await workflow.selectRepair(offer, answer: answer(offer, .reject))
            XCTAssertNil(declined)
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testExpiredRepairOfferDoesNotReadOrChooseAReplacement() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let workflow = f.workflow()
            let offer = try await offered(workflow, fixture: f)
            let before = f.events
            f.runtime.expire()
            do {
                _ = try await workflow.selectRepair(offer, answer: answer(offer, .approve))
                XCTFail("Expired repair offer selected a plan")
            } catch { XCTAssertEqual((error as? Failure)?.code, .deadlineExceeded) }
            XCTAssertEqual(f.events, before)
        }
    }

    func testUnknownSignerNeverBecomesACertificateOrProfileMutation() async throws {
        try await withManualRefresh(.unknownSigner) { f in
            guard case .blocked(.signerUnknown, repair: .unavailable) = try await f.workflow(repair: false).execute(f.request) else {
                return XCTFail()
            }
            XCTAssertFalse(f.events.contains("identity-read"))
            XCTAssertFalse(f.events.contains("certificate-status"))
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testUnknownUnavailableAndRevokedStatusHaveSpecificRefusals() async throws {
        let cases: [(ManualRefreshFixture.Mode, ManualAppRefresh.SignerBlocker)] = [
            (.unknownStatus, .certificateStatusUnknown), (.unavailableStatus, .certificateStatusUnavailable),
            (.revoked, .certificateRevoked)
        ]
        for (mode, expected) in cases {
            try await withManualRefresh(mode) { f in
                guard case .blocked(let blocker, repair: .unavailable) = try await f.workflow(repair: false).execute(f.request) else {
                    return XCTFail()
                }
                XCTAssertEqual(blocker, expected)
                try await assertRefusedWithoutMutation(f)
            }
        }
    }

    func testMissingCurrentInstallationDoesNotOfferAReplacementForAnUnknownSlot() async throws {
        try await withManualRefresh { f in
            guard case .blocked(.installedCopyUnavailable, repair: .unavailable) =
                try await f.workflow(installed: { _ in nil }).execute(f.request) else { return XCTFail() }
            XCTAssertFalse(f.events.contains("repair-plan"))
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testIdentityRevisionAndSelectionChangesRejectTheReadBeforeAdmission() async throws {
        for mode in [ManualRefreshFixture.Mode.staleIdentity, .staleSelectionDuringStatus] {
            try await withManualRefresh(mode) { f in
                do { _ = try await f.workflow().execute(f.request); XCTFail("Stale authority was used") }
                catch { XCTAssertEqual((error as? Failure)?.code, .staleGeneration) }
                try await assertRefusedWithoutMutation(f)
            }
        }
    }

    func testWrongTeamReferenceCannotReadTheCertificateOrAdmitTheAttempt() async throws {
        try await withManualRefresh { f in
            let foreign = try Scope(installationID: f.identity.scope.installationID,
                accountID: f.identity.scope.accountID, teamID: .init("FOREIGN001"))
            let ref = try IdentityReference(identityID: f.identity.identityID, scope: foreign,
                generations: f.identity.generations, inventoryRevision: f.identity.inventoryRevision,
                identityRevision: f.identity.identityRevision)
            let request = try ManualAppRefresh.Request(plan: f.request.plan, installed: f.before, identity: ref)
            do { _ = try await f.workflow().execute(request); XCTFail("Foreign team entered refresh") }
            catch { XCTAssertEqual((error as? Failure)?.code, .staleGeneration) }
            XCTAssertTrue(f.events.isEmpty)
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testManualRefreshRequiresTheWholeInstalledTargetGraph() async throws {
        try await withManualRefresh { f in
            let short = try await f.material.request(f.store, policy: .removeAll, kind: .profileRefresh, sources: .new)
            let original = f.request.plan
            let plan = try AppPlan(command: original.command, selection: original.selection, operationPlan: short.operation,
                attemptID: original.attemptID, expectedInstalledApplications: original.expectedInstalledApplications,
                capabilitySnapshots: original.capabilitySnapshots, provisionPlan: short.plan, issuedAt: f.runtime.now())
            XCTAssertThrowsError(try ManualAppRefresh.Request(plan: plan, installed: f.before, identity: f.identity)) {
                XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            }
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testPrecancelledAndExpiredRequestsPerformNoOwnerReads() async throws {
        try await withManualRefresh { f in
            let workflow = f.workflow()
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await workflow.execute(f.request)
            }
            do { _ = try await task.value; XCTFail() }
            catch { XCTAssertEqual((error as? Failure)?.code, .cancelled) }
            f.runtime.expire()
            do { _ = try await workflow.execute(f.request); XCTFail() }
            catch { XCTAssertEqual((error as? Failure)?.code, .deadlineExceeded) }
            XCTAssertTrue(f.events.isEmpty)
        }
    }

    func testCancellationInTheCertificateReadCannotAdmitOrOfferRepair() async throws {
        try await withManualRefresh(.cancelDuringStatus) { f in
            let workflow = f.workflow()
            let task = Task { try await workflow.execute(f.request) }
            do { _ = try await task.value; XCTFail() }
            catch { XCTAssertEqual((error as? Failure)?.code, .cancelled) }
            XCTAssertTrue(f.events.contains("certificate-status"))
            XCTAssertFalse(f.events.contains("repair-plan"))
            try await assertRefusedWithoutMutation(f)
        }
    }

    func testKeyLossWhileFetchingProfilesDrainsBeforeAnyDeviceDispatch() async throws {
        try await withManualRefresh(.keyLostAfterPreparation) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: .keyMissing) = try await f.workflow().execute(f.request) else {
                return XCTFail("Profile preparation outlived its signing authority")
            }
            XCTAssertTrue(recovery.confirmed.isEmpty)
            XCTAssertFalse(f.events.contains("profile-install"))
            XCTAssertFalse(f.events.contains("repair-plan"))
            XCTAssertEqual(Set(f.runtime.drainedLeases).count, f.material.targets.count)
            let record = try await f.read()
            XCTAssertEqual(record, f.before)
        }
    }

    func testKeyLossAfterFirstReadbackRetainsThatProfileWithoutChangingInstalledState() async throws {
        try await withManualRefresh(.keyLostAfterReadback) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: .keyMissing) = try await f.workflow().execute(f.request) else {
                return XCTFail()
            }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 1)
            XCTAssertFalse(f.events.contains("publish"))
            let record = try await f.read()
            XCTAssertEqual(record, f.before)
        }
    }

    func testProfilePreparationThatOutlivesTheDeadlineCannotSubmit() async throws {
        try await withManualRefresh(.expiredAfterPreparation) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                return XCTFail()
            }
            XCTAssertEqual(recovery.primary.code, .deadlineExceeded)
            XCTAssertFalse(f.events.contains("profile-install"))
            XCTAssertEqual(Set(f.runtime.drainedLeases).count, f.material.targets.count)
        }
    }

    func testLostSecondReplyKeepsExactAttemptAndPreviouslyConfirmedProfile() async throws {
        try await withManualRefresh(.lostSecond) { f in
            let result = try await f.workflow().execute(f.request)
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = result else { return XCTFail() }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertNotNil(recovery.pending)
            XCTAssertTrue(recovery.journal.hasUnresolvedEffects)
            XCTAssertEqual(recovery.journal.operationID, f.request.plan.operationID)
            XCTAssertEqual(recovery.journal.attemptID, f.request.plan.attemptID)
            XCTAssertEqual(recovery.primary.retry, .afterReconciliation)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 2)
            XCTAssertFalse(f.events.contains("publish"))
            XCTAssertFalse(f.events.contains("repair-plan"))
            let record = try await f.read()
            XCTAssertEqual(record, f.before)
            let rendered = String(describing: recovery.primary) + String(reflecting: result)
            XCTAssertFalse(rendered.contains("private-refresh-misagent"))
        }
    }

    func testServiceAcknowledgementAloneCannotConfirmProfileOrAdvanceNextTarget() async throws {
        try await withManualRefresh(.acknowledgementOnly) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                return XCTFail()
            }
            XCTAssertEqual(recovery.primary.code, .unknownOutcome)
            XCTAssertTrue(recovery.confirmed.isEmpty)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 1)
            let record = try await f.read()
            XCTAssertEqual(record, f.before)
        }
    }

    func testMismatchedProfileDigestCannotBeConfirmedOrContinueTheBatch() async throws {
        try await withManualRefresh(.wrongReadbackDigest) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                return XCTFail()
            }
            XCTAssertEqual(recovery.primary.code, .integrityFailure)
            XCTAssertTrue(recovery.confirmed.isEmpty)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 1)
            XCTAssertTrue(recovery.journal.hasUnresolvedEffects)
            XCTAssertNotNil(recovery.result)
            XCTAssertFalse(f.events.contains("publish"))
            let record = try await f.read()
            XCTAssertEqual(record, f.before)
        }
    }

    func testFailedCleanupRetainsItsFactsAndIsNeverRepeated() async throws {
        try await withManualRefresh(.drainFailure) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                return XCTFail()
            }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertNotNil(recovery.cleanup)
            XCTAssertEqual(recovery.cleanupPending.count, f.material.targets.count)
            let leases = f.runtime.drainedLeases
            XCTAssertEqual(leases.count, f.material.targets.count)
            XCTAssertEqual(Set(leases).count, leases.count)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 1)
            XCTAssertFalse(String(reflecting: recovery.cleanup).contains("private-refresh-drain"))
            let record = try await f.read()
            XCTAssertEqual(record, f.before)
        }
    }

    func testPublicationRollbackKeepsTheLastGoodInstalledRevisionAndExactReadbacks() async throws {
        try await withManualRefresh(.publishRollback) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                return XCTFail()
            }
            XCTAssertEqual(recovery.confirmed.count, 3)
            XCTAssertNotNil(recovery.publication)
            XCTAssertNotNil(recovery.installed)
            let record = try await f.read()
            XCTAssertEqual(record, f.before)
            let snapshot = try await f.journal()
            XCTAssertEqual(snapshot.state, .recoveryRequired)
            let journal = OperationJournalStore(store: f.store, schema: f.material.schema)
            let replay = CommittedEventReplayRequest(operationID: f.request.plan.operationID, owner: .appManagement,
                scope: f.before.scope, generations: f.material.scope.generations, after: .init(rawValue: 0))
            guard case .events(let page) = try await CommittedEventOutbox(journal: journal).replay(replay) else {
                return XCTFail("Expected durable recovery events")
            }
            XCTAssertNil(page.terminalSnapshot)
            XCTAssertTrue(page.events.allSatisfy { $0.terminalSnapshot?.state != .succeeded })
        }
    }

    func testLostCommitReceiptReconcilesThroughReopenedM17WithoutRepeatingEffects() async throws {
        try await withManualRefresh(.publishUnknown) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                return XCTFail()
            }
            let event = try XCTUnwrap(recovery.publication)
            let state = try XCTUnwrap(recovery.installed)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.material.schema) else { return XCTFail() }
            let readback = try await f.repository.reconcileOutcome(event, installedState: state, deadline: f.material.deadline)
            guard case .outcomeCommitted(let committed, let installed) = readback?.outcome else { return XCTFail() }
            XCTAssertEqual(committed, event)
            XCTAssertEqual(installed, state)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 3)
            XCTAssertEqual(f.events.filter { $0 == "publish" }.count, 1)
        }
    }

    func testAmbiguousAdmissionFailsClosedAndDoesNotRetryOrPrepareProfiles() async throws {
        try await withManualRefresh(.startUnknown) { f in
            let workflow = f.workflow()
            do { _ = try await workflow.execute(f.request); XCTFail() }
            catch {
                XCTAssertEqual((error as? Failure)?.code, .unknownOutcome)
                XCTAssertEqual((error as? Failure)?.retry, .afterReconciliation)
                XCTAssertFalse(String(reflecting: error).contains("private-refresh-start"))
            }
            do { _ = try await workflow.execute(f.request); XCTFail() }
            catch { XCTAssertEqual((error as? Failure)?.code, .unavailable) }
            XCTAssertEqual(f.events.filter { $0 == "renewal-start" }.count, 1)
            XCTAssertFalse(f.events.contains("profile-prepare"))
        }
    }


    func testCancellationAfterDurableAdmissionRetainsUncertaintyForReadback() async throws {
        try await withManualRefresh { f in
            let workflow = f.workflow(start: { plan in
                _ = try await SourcePipelineFixture.start(plan.operationPlan, plan.identity, f: f.material, repo: f.repository)
                throw CancellationError()
            })
            do {
                _ = try await workflow.execute(f.request)
                XCTFail("Cancelled admission was delivered as a renewal")
            } catch {
                XCTAssertEqual((error as? Failure)?.code, .cancelled)
                XCTAssertEqual((error as? Failure)?.effectCertainty, .unknown)
                XCTAssertEqual((error as? Failure)?.retry, .afterReconciliation)
            }
            let admitted = try await f.journal()
            XCTAssertEqual(admitted.state, .running)
            XCTAssertTrue(admitted.effects.isEmpty)
            XCTAssertFalse(f.events.contains("profile-prepare"))
            let installed = try await f.read()
            XCTAssertEqual(installed, f.before)
        }
    }

    func testConcurrentTriggersStartOnlyOneProfileRenewal() async throws {
        try await withManualRefresh { f in
            let workflow = f.workflow()
            let finished = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        guard case .renewed = try? await workflow.execute(f.request) else { return false }
                        return true
                    }
                }
                var count = 0
                for await renewed in group where renewed { count += 1 }
                return count
            }
            XCTAssertEqual(finished, 1)
            XCTAssertEqual(f.events.filter { $0 == "renewal-start" }.count, 1)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 3)
        }
    }

    func testSupportedDiagnosticsRedactAllScopedRepairAndRefreshValues() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let workflow = f.workflow()
            let result = try await workflow.execute(f.request)
            guard case .blocked(.signerChanged, repair: .offered(let offer)) = result else { return XCTFail() }
            let values = [String(describing: f.request), String(reflecting: f.request), String(reflecting: offer),
                String(describing: offer), String(reflecting: result), String(describing: result)]
            for value in values {
                for sentinel in [f.before.scope.installationID.rawValue.uuidString, f.before.key.deviceID.rawValue.uuidString,
                    f.before.originalMainBundleID.rawValue, f.request.plan.operationID.rawValue.uuidString, "private-executable-signer"] {
                    XCTAssertFalse(value.localizedCaseInsensitiveContains(sentinel))
                }
            }
        }
    }

    private func offered(_ workflow: ManualAppRefresh, fixture: ManualRefreshFixture) async throws -> ManualAppRefresh.RepairOffer {
        guard case .blocked(.signerChanged, repair: .offered(let offer)) = try await workflow.execute(fixture.request) else {
            throw fixture.failure(.invariantViolation)
        }
        return offer
    }

    private func answer(_ offer: ManualAppRefresh.RepairOffer, _ choice: DecisionChoice) -> DecisionAnswer {
        .init(requestID: offer.decision.id, operationID: offer.decision.operationID, attemptID: offer.decision.attemptID,
            generations: offer.decision.generations, choice: choice)
    }

    private func assertRefusedWithoutMutation(_ f: ManualRefreshFixture, file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertFalse(f.events.contains("renewal-start"), file: file, line: line)
        XCTAssertFalse(f.events.contains("profile-prepare"), file: file, line: line)
        XCTAssertFalse(f.events.contains("profile-install"), file: file, line: line)
        XCTAssertFalse(f.events.contains("unexpected-identity-effect"), file: file, line: line)
        XCTAssertFalse(f.events.contains("publish"), file: file, line: line)
        let record = try await f.read()
        XCTAssertEqual(record, f.before, file: file, line: line)
        do {
            _ = try await f.journal()
            XCTFail("A refused attempt has a durable admission", file: file, line: line)
        } catch { XCTAssertNotNil(error as? Failure, file: file, line: line) }
    }
}
