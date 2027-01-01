@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0023Tests: XCTestCase {
    func testRenewalDatesAndExactProfileObservationsSurviveReopen() async throws {
        try await withManualRefresh { f in
            guard case .renewed(let event, let state, let confirmations) = try await f.workflow().execute(f.request) else {
                return XCTFail("Expected committed profile-only renewal")
            }
            try await reopen(f)
            let input = try request(f)
            let result = try await history(f).inspect(input, deadline: f.material.deadline)
            XCTAssertEqual(result.attempt, event.terminalSnapshot)
            XCTAssertEqual(result.installed, state.currentRecord)
            XCTAssertEqual(result.installed.lastRefreshAt, InstallMaterialFixture.wall)
            XCTAssertEqual(result.installed.expiresAt, f.material.profiles[0].expiresAt)
            XCTAssertEqual(result.installed.signer, f.before.signer)
            XCTAssertEqual(result.installed.artifactID, f.before.artifactID)
            XCTAssertEqual(result.observedProfiles.count, f.material.targets.count)
            for proof in confirmations {
                XCTAssertEqual(result.installed.profileBindings.first { $0.target.path == proof.binding.target.path },
                               proof.binding)
                let observation = try XCTUnwrap(result.observedProfiles.first { $0.effectID == proof.receipt.effectID })
                XCTAssertEqual(observation.profileID, proof.binding.profileID)
                XCTAssertEqual(observation.observedAt, proof.observation.observedAt)
            }
            XCTAssertEqual(f.events.filter { $0 == "publish" }.count, 1)
        }
    }

    func testAcknowledgedRenewalWithFailedSaveRetainsDatesAndNoCompletedHistory() async throws {
        try await withManualRefresh(.publishRollback) { f in
            let pending = try await failedRenewal(f)
            let event = try XCTUnwrap(pending.publication)
            let installed = try XCTUnwrap(pending.installed)
            try await reopen(f)
            let input = try request(f)
            let owner = try history(f)
            let result = try await owner.inspect(input, deadline: f.material.deadline)
            XCTAssertEqual(result.attempt.state, .recoveryRequired)
            XCTAssertEqual(result.attempt.recoveryReason, .commitOutcomeUnknown)
            XCTAssertNil(result.attempt.completion)
            XCTAssertEqual(result.observedProfiles.count, 3)
            XCTAssertEqual(result.installed, f.before)
            XCTAssertEqual(result.installed.expiresAt, f.before.expiresAt)
            let receipt = try await owner.reconcilePublication(event, installed: installed, for: input,
                deadline: f.material.deadline)
            XCTAssertNil(receipt)
            let diagnostics = try diagnostics(f)
            await expect(.unavailable, input: nil) {
                try await diagnostics.collectCompleted(replay(input), deadline: f.material.deadline)
            }
            let p19 = try await diagnostics.history(scope: f.before.scope, generations: f.material.scope.generations,
                deadline: f.material.deadline)
            XCTAssertTrue(p19.history.refreshAttempts.isEmpty)
            XCTAssertTrue(p19.history.errors.isEmpty)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 3)
            XCTAssertEqual(f.events.filter { $0 == "publish" }.count, 1)
        }
    }

    func testLostSaveReceiptUsesExactReadbackAndDeduplicatesCompletedHistory() async throws {
        try await withManualRefresh(.publishUnknown) { f in
            let pending = try await failedRenewal(f)
            let event = try XCTUnwrap(pending.publication)
            let installed = try XCTUnwrap(pending.installed)
            try await reopen(f)
            let input = try request(f)
            let owner = try history(f)
            for _ in 0..<2 {
                let proof = try await owner.reconcilePublication(event, installed: installed, for: input,
                    deadline: f.material.deadline)
                XCTAssertEqual(proof?.outcome, .outcomeCommitted(event, installedState: installed))
                try await diagnostics(f).collectCompleted(replay(input), deadline: f.material.deadline)
            }
            let now = try await owner.inspect(input, deadline: f.material.deadline)
            XCTAssertEqual(now.attempt, event.terminalSnapshot)
            XCTAssertEqual(now.installed, installed.currentRecord)
            let p19 = try await diagnostics(f).history(scope: f.before.scope, generations: f.material.scope.generations,
                deadline: f.material.deadline)
            XCTAssertEqual(p19.history.refreshAttempts.count, 1)
            XCTAssertEqual(p19.history.refreshAttempts.first?.id.eventRevision, event.committedRevision)
            XCTAssertEqual(p19.history.refreshAttempts.first?.state, .succeeded)
            XCTAssertTrue(p19.history.errors.isEmpty)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 3)
            XCTAssertEqual(f.events.filter { $0 == "publish" }.count, 1)
        }
    }

    func testFailedAttemptUsesExistingRedactedErrorAndRefreshHistory() async throws {
        try await withManualRefresh { f in
            let input = try request(f)
            let initial = try OperationSnapshot(plan: input.plan, attemptID: input.attemptID)
            _ = try await f.repository.persist(.admit(plan: input.plan, initialSnapshot: initial),
                recovery: .init(operationResources: .resourceFree))
            let classification = FailureClassification(domain: .application, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none)
            let failure = Failure(classification: classification, operationID: input.plan.operationID,
                attemptID: input.attemptID, scope: f.before.scope, backendCode: 6293)
            let event = OperationEvent(operationID: initial.operationID, attemptID: initial.attemptID,
                expectedRevision: initial.revision, payload: .transition(to: .failed, evidence: .invalidPlan(failure)))
            let failed = try OperationReducer().reduce(initial, event)
            let terminal = try CommittedOperationEvent(before: initial, event: event, committedSnapshot: failed)
            let journal = OperationJournalStore(store: f.store, schema: f.material.schema)
            _ = try await journal.journal(.commitOutcome(event: terminal, installedState: nil), owner: .appManagement,
                recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            let result = try await history(f).inspect(input, deadline: f.material.deadline)
            XCTAssertEqual(result.attempt, failed)
            XCTAssertEqual(result.attempt.failure?.classification, classification)
            XCTAssertEqual(result.installed, f.before)
            XCTAssertTrue(result.observedProfiles.isEmpty)
            let owner = try diagnostics(f)
            try await owner.collectCompleted(replay(input), deadline: f.material.deadline)
            let p19 = try await owner.history(scope: f.before.scope, generations: input.plan.context.generations,
                deadline: f.material.deadline)
            XCTAssertEqual(p19.history.refreshAttempts, p19.history.errors)
            XCTAssertEqual(p19.history.errors.count, 1)
            XCTAssertEqual(p19.history.errors.first?.failure, classification)
            XCTAssertFalse(String(reflecting: p19.history.errors).contains("6293"))
            XCTAssertFalse(f.events.contains("profile-install"))
        }
    }

    func testPublicationReadbackRejectsInexactInstalledSnapshot() async throws {
        try await withManualRefresh(.publishUnknown) { f in
            let pending = try await failedRenewal(f)
            let event = try XCTUnwrap(pending.publication)
            let state = try XCTUnwrap(pending.installed)
            // The same scope, operation and profile IDs do not authorize a substituted
            // installed observation. M17 must match the complete original transaction.
            let inexact = try AppInstalledStateSnapshot(operationID: state.operationID, scope: state.scope,
                generations: state.generations, key: state.key, presence: state.presence, currentRecord: state.currentRecord,
                lastKnownGoodRecord: state.lastKnownGoodRecord, observedAt: state.observedAt.addingTimeInterval(1),
                evidence: state.evidence)
            let input = try request(f)
            let owner = try history(f)
            await expect(.staleGeneration, input: input) {
                _ = try await owner.reconcilePublication(event, installed: inexact, for: input,
                    deadline: f.material.deadline)
            }
            let saved = try await f.read()
            XCTAssertEqual(saved, state.currentRecord)
        }
    }

    func testPartialUnknownAndAcknowledgementOnlyKeepLastGoodDates() async throws {
        for mode in [ManualRefreshFixture.Mode.lostSecond, .acknowledgementOnly] {
            try await withManualRefresh(mode) { f in
                let pending = try await failedRenewal(f)
                let result = try await history(f).inspect(request(f), deadline: f.material.deadline)
                XCTAssertEqual(result.attempt.state, .recoveryRequired)
                XCTAssertTrue(result.attempt.hasUnresolvedEffects)
                XCTAssertEqual(result.attempt.effectCertainty, .unknown)
                XCTAssertEqual(result.observedProfiles.map(\.profileID), pending.confirmed.map { $0.binding.profileID })
                XCTAssertEqual(result.observedProfiles.count, mode == .lostSecond ? 1 : 0)
                XCTAssertEqual(result.installed, f.before)
                XCTAssertFalse(f.events.contains("publish"))
            }
        }
    }

    func testCleanupFailureLeavesObservedProfileSeparateFromSavedTiming() async throws {
        try await withManualRefresh(.drainFailure) { f in
            let pending = try await failedRenewal(f)
            XCTAssertNotNil(pending.cleanup)
            let result = try await history(f).inspect(request(f), deadline: f.material.deadline)
            XCTAssertEqual(result.observedProfiles.count, 1)
            XCTAssertEqual(result.attempt.state, .recoveryRequired)
            XCTAssertEqual(result.installed, f.before)
            XCTAssertEqual(f.runtime.drainedLeases.count, Set(f.runtime.drainedLeases).count)
        }
    }

    func testFullResignHistoryHasItsOwnCommittedAttemptAndExactDates() async throws {
        try await withSourcePipeline(.success, kind: .fullResign) { f in
            let input = try RefreshTimingHistory.Request(plan: f.plan, attemptID: f.initial.attemptID, selection: f.selection)
            guard case .installed(let event, let state, _, _) = try await resign(f) else {
                return XCTFail("Expected committed full resign")
            }
            let owner = try makeHistory(f.repository, material: f.material, clock: f)
            let result = try await owner.inspect(input, deadline: f.material.deadline)
            XCTAssertEqual(result.attempt, event.terminalSnapshot)
            XCTAssertEqual(result.attempt.plan.kind, .fullResign)
            XCTAssertEqual(result.installed, state.currentRecord)
            XCTAssertEqual(result.installed.expiresAt, f.material.profiles[0].expiresAt)
            XCTAssertNotEqual(result.installed.signer, f.before?.signer)
            XCTAssertTrue(result.observedProfiles.isEmpty)
        }
    }

    func testFullResignPublicationFailureAndLostReceiptUseTheSameReadBoundary() async throws {
        for mode in [SourcePipelineFixture.Mode.rollback, .unknownCommit] {
            try await withSourcePipeline(mode, kind: .fullResign) { f in
                let input = try RefreshTimingHistory.Request(plan: f.plan, attemptID: f.initial.attemptID, selection: f.selection)
                guard case .recoveryRequired(let recovery) = try await resign(f) else {
                    return XCTFail("Expected exact publication recovery")
                }
                let pending = try XCTUnwrap(recovery.installation)
                let event = try XCTUnwrap(pending.publication)
                let installed = try XCTUnwrap(pending.readback?.installed)
                let owner = try makeHistory(f.repository, material: f.material, clock: f)
                let readback = try await owner.reconcilePublication(event, installed: installed, for: input,
                    deadline: f.material.deadline)
                let result = try await owner.inspect(input, deadline: f.material.deadline)
                if mode == .rollback {
                    XCTAssertNil(readback)
                    XCTAssertEqual(result.attempt.state, .recoveryRequired)
                    XCTAssertEqual(result.installed, f.before)
                } else {
                    XCTAssertEqual(readback?.outcome, .outcomeCommitted(event, installedState: installed))
                    XCTAssertEqual(result.attempt.state, .succeeded)
                    XCTAssertEqual(result.installed, installed.currentRecord)
                }
                XCTAssertEqual(f.events.filter { $0 == "publish" }.count, 1)
            }
        }
    }

    func testWrongAttemptAndWrongReturnedSlotFailClosed() async throws {
        try await withManualRefresh { f in
            _ = try await f.workflow().execute(f.request)
            let plan = f.request.plan
            let wrong = try RefreshTimingHistory.Request(plan: plan.operationPlan, attemptID: .init(UUID()),
                selection: plan.selection)
            let owner = try history(f)
            await expect(.staleGeneration, input: wrong) {
                _ = try await owner.inspect(wrong, deadline: f.material.deadline)
            }
            let input = try request(f)
            let stale = try makeHistory(f.repository, material: f.material, clock: f.runtime, installed: { _, _, _, _ in f.before })
            await expect(.staleGeneration, input: input) {
                _ = try await stale.inspect(input, deadline: f.material.deadline)
            }
        }
    }

    func testRejectsSelectionFromAnotherStoreAndNonRefreshPlan() async throws {
        try await withSourcePipeline(kind: .install) { f in
            XCTAssertThrowsError(try RefreshTimingHistory.Request(plan: f.plan, attemptID: f.initial.attemptID,
                selection: f.selection)) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        }
        try await withManualRefresh { f in
            let plan = f.request.plan
            let foreign = try Scope(installationID: .init(UUID()), accountID: plan.selection.scope.accountID,
                teamID: plan.selection.scope.teamID, deviceID: f.before.key.deviceID, appID: .installed(f.before.key))
            let selection = try SelectionContext(scope: foreign, selectedApplications: plan.selection.selectedApplications,
                configurationRevision: plan.selection.configurationRevision, generations: plan.selection.generations,
                interactionPolicy: .foreground, deadline: plan.selection.deadline)
            XCTAssertThrowsError(try RefreshTimingHistory.Request(plan: plan.operationPlan, attemptID: plan.attemptID,
                selection: selection)) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        }
    }

    func testReadBudgetIsIndependentFromExpiredOperationAndCancellationChecks() async throws {
        try await withManualRefresh { f in
            _ = try await f.workflow().execute(f.request)
            let input = try request(f)
            let owner = try history(f)
            f.runtime.expire()
            await expect(.deadlineExceeded, input: input) {
                _ = try await owner.inspect(input, deadline: f.material.deadline)
            }
            let fresh = MonotonicDeadline(instant: .init(uptimeNanoseconds: f.runtime.now().uptimeNanoseconds + 10))
            let retained = try await owner.inspect(input, deadline: fresh)
            XCTAssertEqual(retained.attempt.state, .succeeded)
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await owner.inspect(input, deadline: fresh)
            }
            await expect(.cancelled, input: input) { _ = try await cancelled.value }
        }
    }

    func testGenerationAndCancellationAfterInstalledReadPreventDelivery() async throws {
        try await withManualRefresh { f in
            _ = try await f.workflow().execute(f.request)
            let input = try request(f)
            let fence = ConfigurationGenerationFenceCoordinator(
                initial: [f.before.scope: f.material.scope.generations], clock: f.runtime)
            let owner = try makeHistory(f.repository, material: f.material, clock: f.runtime, fence: fence,
                installed: { _, _, _, _ in
                    let value = try await f.read()
                    try await fence.replace(.init(), for: f.before.scope)
                    return value
                })
            await expect(.staleGeneration, input: input) { _ = try await owner.inspect(input, deadline: f.material.deadline) }
            let cancelOwner = try makeHistory(f.repository, material: f.material, clock: f.runtime,
                installed: { _, _, _, _ in
                    let value = try await f.read()
                    withUnsafeCurrentTask { $0?.cancel() }
                    return value
                })
            let task = Task { try await cancelOwner.inspect(input, deadline: f.material.deadline) }
            await expect(.cancelled, input: input) { _ = try await task.value }
        }
    }

    func testReadFailuresAndScopeDiagnosticsAreRedacted() async throws {
        try await withManualRefresh { f in
            _ = try await f.workflow().execute(f.request)
            let input = try request(f)
            let before = try await history(f).inspect(input, deadline: f.material.deadline)
            let owner = try makeHistory(f.repository, material: f.material, clock: f.runtime,
                installed: { _, _, _, _ in
                    throw NSError(domain: "private-refresh-reader", code: 5302,
                        userInfo: [NSLocalizedDescriptionKey: f.before.key.effectiveBundleID.rawValue])
                })
            do {
                _ = try await owner.inspect(input, deadline: f.material.deadline)
                XCTFail("Expected storage read failure")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .persistenceFailure)
                XCTAssertEqual(failure.retry, .safeRead)
                XCTAssertEqual(failure.backendCode, 5302)
                let text = "\(input) \(String(reflecting: input)) \(before) \(String(reflecting: before)) \(failure) \(String(reflecting: failure))"
                for value in ["private-refresh-reader", "5302", f.before.key.effectiveBundleID.rawValue,
                              f.before.scope.installationID.rawValue.uuidString, f.request.plan.operationID.rawValue.uuidString] {
                    XCTAssertFalse(text.contains(value))
                }
            }
            let saved = try await f.read()
            XCTAssertEqual(saved, before.installed)
        }
    }

    private func request(_ f: ManualRefreshFixture) throws -> RefreshTimingHistory.Request {
        try .init(plan: f.request.plan.operationPlan, attemptID: f.request.plan.attemptID, selection: f.request.plan.selection)
    }

    private func makeHistory(
        _ owner: AppManagementRepository, material: InstallMaterialFixture, clock: any MonotonicClock,
        fence: (any ConfigurationGenerationFence)? = nil, installed: RefreshTimingHistory.ReadInstalled? = nil
    ) throws -> RefreshTimingHistory {
        RefreshTimingHistory(readAttempt: owner.recoverySnapshot, readInstalled: installed ?? owner.record,
            readPublication: owner.reconcileOutcome, generations: fence ?? ConfigurationGenerationFenceCoordinator(
                initial: [material.scope.scope: material.scope.generations], clock: clock), clock: clock)
    }

    private func history(_ f: ManualRefreshFixture) throws -> RefreshTimingHistory {
        try makeHistory(f.repository, material: f.material, clock: f.runtime)
    }

    private func failedRenewal(_ f: ManualRefreshFixture) async throws -> ProfileOnlyRenewal.Recovery {
        guard case .recoveryRequired(let value, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
            throw TimingTestError.missingRecovery
        }
        return value
    }

    private func reopen(_ f: ManualRefreshFixture) async throws {
        try await f.store.close()
        guard case .ready = try await f.store.open(f.material.schema) else { throw TimingTestError.missingRecovery }
    }

    private func diagnostics(_ f: ManualRefreshFixture) throws -> DiagnosticHistoryRepository {
        let m = f.material
        let journal = OperationJournalStore(store: f.store, schema: m.schema)
        let owner = try DiagnosticsRepository(installationID: m.base.installation, schema: m.schema, store: f.store,
            files: m.files, generations: ConfigurationGenerationFenceCoordinator(
                initial: [m.scope.scope: m.scope.generations], clock: f.runtime),
            discovery: ResourceRecoveryStore(store: f.store, schema: m.schema, clock: f.runtime, protectedFiles: m.files),
            clock: f.runtime, wallClock: { InstallMaterialFixture.wall })
        return DiagnosticHistoryRepository(diagnostics: owner, outbox: CommittedEventOutbox(journal: journal), clock: f.runtime,
            wallClock: { InstallMaterialFixture.wall })
    }

    private func replay(_ request: RefreshTimingHistory.Request) -> CommittedEventReplayRequest {
        .init(operationID: request.plan.operationID, owner: .appManagement, scope: request.plan.context.scope,
              generations: request.plan.context.generations, after: .init(rawValue: 0))
    }

    private func resign(_ f: SourcePipelineFixture) async throws -> FullInstallation.Result {
        let m = f.material
        let scope = try SettingScope(installationID: m.base.installation, accountID: m.scope.accountID,
            teamID: m.scope.teamID, deviceID: m.installed.deviceID, appID: .installed(m.installed))
        let overrides = try m.targets.map {
            try M08PropertyListOverride(bundleIdentifier: $0.originalBundleID,
                values: ["CFBundleDisplayName": .string("private-history-resign")])
        }
        let saved = try M08ApplicationConfiguration(scope: scope, revision: .init(rawValue: 1), propertyListOverrides: overrides)
        let stage = try StageLease(id: UUID(), source: m.artifact, manifest: m.manifest, operation: m.operation,
            context: f.plan.context, deadline: m.deadline, stageRevision: 1, issuedAt: f.now())
        let customization = try InfoPlistCustomization.plan(stage: stage, manifest: m.manifest, context: f.plan.context,
            saved: saved, edited: nil, revision: 1, at: f.now())
        let request = try FullResign.Request(installed: XCTUnwrap(f.before),
            installation: f.installation(customization: customization))
        return try await FullResign(pipeline: f.pipeline()).execute(request)
    }

    private func expect(_ code: FailureCode, input: RefreshTimingHistory.Request?, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected refresh history failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let input {
                XCTAssertEqual(failure.operationID, input.plan.operationID, file: file, line: line)
                XCTAssertEqual(failure.attemptID, input.attemptID, file: file, line: line)
                XCTAssertEqual(failure.scope, input.plan.context.scope, file: file, line: line)
            }
        } catch {
            XCTFail("Expected typed refresh history failure", file: file, line: line)
        }
    }
}

private enum TimingTestError: Error { case missingRecovery }
