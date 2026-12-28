@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0017Tests: XCTestCase {
    func testForgettingRetainsProtectedOriginalAndHistoryAndLeavesSameBundleOnOtherDevice() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        var store = try await fixture.open()
        var owner = try fixture.owner(store)
        let hold = try await fixture.artifact(17, store: store)
        let original = try fixture.record(1, hold: hold, signing: 1, profileRevision: 1)
        try await seed(original, in: fixture, owner: owner, hold: hold)
        let otherSlot = InstalledApplicationKey(deviceID: .init(rawValue: UUID()), effectiveBundleID: fixture.key.effectiveBundleID)
        let otherScope = try Scope(installationID: fixture.scope.installationID, accountID: fixture.scope.accountID,
            teamID: fixture.scope.teamID, deviceID: otherSlot.deviceID, appID: .installed(otherSlot))
        try await fixture.fence.replace(fixture.generations, for: otherScope)
        let other = try fixture.record(1, scope: otherScope, id: .init(UUID()))
        try await seed(other, in: fixture, owner: owner)

        let intent = try makeIntent(original, fixture)
        let decision = ForgetRecordDecision()
        let receipt = try await workflow(fixture, owner, decision).execute(intent)
        guard case .outcomeCommitted(let event, installedState: nil) = receipt.outcome else {
            return XCTFail("Expected committed local removal without a device observation")
        }
        XCTAssertEqual(event.terminalSnapshot?.plan.kind, .forgetRecord)
        XCTAssertEqual(event.terminalSnapshot?.effects, [])
        XCTAssertEqual(event.terminalSnapshot?.completion?.observedEffectIDs, [])
        XCTAssertEqual(event.terminalSnapshot?.scope, intent.selection.scope)
        let prompts = await decision.prompts
        XCTAssertEqual(prompts, [ForgetRecordPrompt(intent: intent)])
        try await store.close()

        store = try await fixture.open()
        owner = try fixture.owner(store)
        let reopened = try await fixture.read(owner)
        let installed = try XCTUnwrap(reopened)
        XCTAssertEqual(installed.installedApplicationID, original.installedApplicationID)
        XCTAssertEqual(installed.key, original.key)
        XCTAssertEqual(installed.scope, original.scope)
        XCTAssertEqual(installed.activity, .tombstone)
        XCTAssertEqual(installed.revision.rawValue, 2)
        XCTAssertEqual(installed.artifactID, original.artifactID)
        XCTAssertEqual(installed.manifestID, original.manifestID)
        XCTAssertEqual(installed.profileBindings, original.profileBindings)
        XCTAssertEqual(installed.signer, original.signer)
        XCTAssertEqual(installed.evidence, original.evidence)
        XCTAssertEqual(installed.version, original.version)
        XCTAssertEqual(installed.installedAt, original.installedAt)
        let unaffected = try await owner.record(other.installedApplicationID, scope: otherScope,
                                                generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(unaffected, other)
        let archived = try await owner.reconcileForgottenRecord(intent, deadline: fixture.deadline)
        XCTAssertEqual(archived, event)
        let inventory = try await fixture.artifacts(store).inventory(fixture.inventory(store))
        guard case .complete = inventory.end else { return XCTFail("Expected complete protected-original inventory") }
        XCTAssertTrue(inventory.entries.contains {
            $0.holder == .appManagement && $0.source == .retained(.installedApplication(original.installedApplicationID))
                && $0.resource.reference == .file(hold.file)
        })
        let privateValues = [original.key.effectiveBundleID.rawValue, original.version, fixture.scope.accountID!.rawValue.uuidString,
                             fixture.scope.teamID!.rawValue, fixture.key.deviceID.rawValue.uuidString]
        for value in privateValues {
            for diagnostic in [String(reflecting: intent), String(describing: prompts[0]), String(reflecting: receipt)] {
                XCTAssertFalse(diagnostic.contains(value))
            }
        }
        try await store.close()
    }

    func testInactiveRecordCanBeForgottenWithoutAnUninstallReceipt() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let original = try fixture.record(1, activity: .inactive)
        try await seed(original, in: fixture, owner: owner)
        let intent = try makeIntent(original, fixture)
        let receipt = try await workflow(fixture, owner, ForgetRecordDecision()).execute(intent)
        guard case .outcomeCommitted(let event, installedState: nil) = receipt.outcome else {
            return XCTFail("Expected local outcome")
        }
        XCTAssertEqual(event.terminalSnapshot?.effects, [])
        let row = try await fixture.read(owner)
        XCTAssertEqual(row?.activity, .tombstone)
        try await store.close()
    }

    func testUpdatedRevisionWhileDecisionIsOpenPreservesTheNewRecord() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let original = try fixture.record(1)
        try await seed(original, in: fixture, owner: owner)
        let intent = try makeIntent(original, fixture)
        let replacement = try fixture.record(2)
        let decision = ForgetRecordDecision {
            let update = try await fixture.completion(.update, owner: owner)
            _ = try await owner.commitOutcome(update, installedState: fixture.observation(update, current: replacement, prior: original),
                                              holds: [], recovery: fixture.eventResources)
        }
        await fixture.expect(.staleGeneration, privateValues: [original.key.effectiveBundleID.rawValue]) {
            _ = try await self.workflow(fixture, owner, decision).execute(intent)
        }
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, replacement)
        await assertNoJournal(intent, owner, fixture)
        try await store.close()
    }

    func testApprovalCannotBeReboundToANewerRevisionUsingTheSameOperationIDs() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let original = try fixture.record(1)
        try await seed(original, in: fixture, owner: owner)
        let reviewed = try makeIntent(original, fixture)
        let replacement = try fixture.record(2)
        let update = try await fixture.completion(.update, owner: owner)
        _ = try await owner.commitOutcome(update, installedState: fixture.observation(update, current: replacement, prior: original),
                                           holds: [], recovery: fixture.eventResources)
        let rebound = try makeIntent(replacement, fixture, operation: reviewed.operation)
        await fixture.expect(.userRejected) { _ = try await owner.commitForgetRecord(rebound, approval: self.approve(reviewed)) }
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, replacement)
        await assertNoJournal(rebound, owner, fixture)
        try await store.close()
    }

    func testDecisionCannotBeReusedAfterGenerationChange() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let record = try fixture.record(1)
        try await seed(record, in: fixture, owner: owner)
        let intent = try makeIntent(record, fixture)
        let later = ContextGenerations(account: fixture.generations.account, team: fixture.generations.team,
                                       device: .init(rawValue: 2))
        let decision = ForgetRecordDecision {
            try await fixture.fence.replace(later, for: fixture.scope)
        }
        await fixture.expect(.staleGeneration) { _ = try await self.workflow(fixture, owner, decision).execute(intent) }
        try await fixture.fence.replace(fixture.generations, for: fixture.scope)
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, record)
        await assertNoJournal(intent, owner, fixture)
        try await store.close()
    }

    func testOtherAccountAndWrongRecordIDCannotUseSameNaturalSlot() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let record = try fixture.record(1)
        try await seed(record, in: fixture, owner: owner)
        let other = try Scope(installationID: fixture.scope.installationID, accountID: .init(UUID()),
            teamID: .init("PRIVATE-UNRELATED-TEAM"), deviceID: fixture.scope.deviceID, appID: fixture.scope.appID)
        try await fixture.fence.replace(fixture.generations, for: other)
        let wrongOwner = try makeIntent(record, fixture, scope: other)
        let wrongRecord = try makeIntent(fixture.record(1, id: .init(UUID())), fixture)
        let decision = ForgetRecordDecision()
        await fixture.expect(.staleGeneration, privateValues: [other.teamID!.rawValue]) {
            _ = try await owner.commitForgetRecord(wrongOwner, approval: self.approve(wrongOwner))
        }
        await fixture.expect(.unavailable) {
            _ = try await self.workflow(fixture, owner, decision).execute(wrongRecord)
        }
        let prompts = await decision.prompts
        XCTAssertTrue(prompts.isEmpty)
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, record)
        await assertNoJournal(wrongOwner, owner, fixture)
        await assertNoJournal(wrongRecord, owner, fixture)
        try await store.close()
    }

    func testOnlyMatchingForegroundApprovalCanReachTheWriter() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let record = try fixture.record(1)
        try await seed(record, in: fixture, owner: owner)
        let intent = try makeIntent(record, fixture)
        let unrelated = try makeIntent(record, fixture)
        let decisions = ForgetRecordDecision(choice: .reject)
        await fixture.expect(.userRejected) { _ = try self.makeIntent(record, fixture, interaction: .backgroundReadOnly) }
        await fixture.expect(.userRejected) { _ = try await self.workflow(fixture, owner, decisions).execute(intent) }
        await fixture.expect(.userRejected) { _ = try await owner.commitForgetRecord(intent, approval: self.approve(unrelated)) }
        let first = try OperationSnapshot(plan: intent.plan, attemptID: intent.operation.attemptID)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        await fixture.expect(.userRejected) {
            _ = try await journal.journal(.admit(plan: intent.plan, initialSnapshot: first), owner: .appManagement)
        }
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, record)
        await assertNoJournal(intent, owner, fixture)
        try await store.close()
    }

    func testExistingInstalledOperationLockPreventsLocalForget() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let original = try fixture.record(1)
        try await seed(original, in: fixture, owner: owner)
        let pending = try await fixture.submitted(.update, owner: owner)
        let intent = try makeIntent(original, fixture)
        let before = try await store.recoveryStoreRevision(schema: fixture.schema)
        await fixture.expect(.staleGeneration) { _ = try await self.workflow(fixture, owner, ForgetRecordDecision()).execute(intent) }
        let revision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let ongoing = try await owner.recoverySnapshot(pending.operationID, scope: pending.scope,
                                                       generations: pending.generations, deadline: fixture.deadline)
        XCTAssertEqual(ongoing, pending)
        XCTAssertEqual(revision, before)
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, original)
        await assertNoJournal(intent, owner, fixture)
        try await store.close()
    }

    func testConcurrentApprovedForgetsOfOneRevisionCommitOnce() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let record = try fixture.record(1)
        try await seed(record, in: fixture, owner: owner)
        let first = try makeIntent(record, fixture)
        let second = try makeIntent(record, fixture)
        let firstApproval = try approve(first)
        let secondApproval = try approve(second)
        let one = Task { try await owner.commitForgetRecord(first, approval: firstApproval) }
        let two = Task { try await owner.commitForgetRecord(second, approval: secondApproval) }
        var committed: [OperationID] = []
        var failures: [FailureCode] = []
        for result in await [one.result, two.result] {
            switch result {
            case .success(let receipt):
                guard case .outcomeCommitted(_, installedState: nil) = receipt.outcome else {
                    return XCTFail("Expected terminal local commit")
                }
                committed.append(receipt.operationID)
            case .failure(let failure as Failure):
                failures.append(failure.code)
            case .failure:
                XCTFail("Expected typed stale failure")
            }
        }
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(failures, [.staleGeneration])
        let row = try await fixture.read(owner)
        XCTAssertEqual(row?.revision.rawValue, 2)
        XCTAssertEqual(row?.activity, .tombstone)
        let rejected = committed.first == first.operation.operationID ? second : first
        await assertNoJournal(rejected, owner, fixture)
        try await store.close()
    }

    func testFaultsRollBackAdmissionTombstoneAndOutbox() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let original = try fixture.record(1)
        try await seed(original, in: fixture, owner: owner)
        let before = try await store.recoveryStoreRevision(schema: fixture.schema)
        for fault in [PrivateStoreFault.failAfterFirstMutation, .failAfterOutboxWrite, .saveFailedBeforeCommit] {
            let intent = try makeIntent(original, fixture)
            await store.armFaultForTesting(fault)
            await fixture.expect(.persistenceFailure) {
                _ = try await self.workflow(fixture, owner, ForgetRecordDecision()).execute(intent)
            }
            let row = try await fixture.read(owner)
            let revision = try await store.recoveryStoreRevision(schema: fixture.schema)
            XCTAssertEqual(row, original)
            XCTAssertEqual(revision, before)
            await assertNoJournal(intent, owner, fixture)
        }
        let retry = try makeIntent(original, fixture)
        _ = try await workflow(fixture, owner, ForgetRecordDecision()).execute(retry)
        let row = try await fixture.read(owner)
        XCTAssertEqual(row?.activity, .tombstone)
        try await store.close()
    }

    func testUnknownCommitReconcilesOriginalOperationAfterReopenWithoutAnyWrite() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        var store = try await fixture.open()
        let original = try fixture.record(1)
        let firstOwner = try fixture.owner(store)
        try await seed(original, in: fixture, owner: firstOwner)
        let intent = try makeIntent(original, fixture)
        let approval = try approve(intent)
        await store.armFaultForTesting(.unknownAfterSave)
        let receipt = try await firstOwner.commitForgetRecord(intent, approval: approval)
        guard case .unknown(let failure) = receipt.outcome else { return XCTFail("Expected uncertain save acknowledgement") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)
        XCTAssertEqual(failure.operationID, intent.operation.operationID)
        XCTAssertEqual(failure.attemptID, intent.operation.attemptID)
        let before = try await store.recoveryStoreRevision(schema: fixture.schema)
        try await store.close()
        store = try await fixture.open()
        let owner = try fixture.owner(store)
        let event = try await owner.reconcileForgottenRecord(intent, deadline: fixture.deadline)
        XCTAssertEqual(event.operationID, intent.operation.operationID)
        XCTAssertEqual(event.attemptID, intent.operation.attemptID)
        XCTAssertEqual(event.terminalSnapshot?.state, .succeeded)
        XCTAssertEqual(event.terminalSnapshot?.effects, [])
        await fixture.expect(.staleGeneration) { _ = try await owner.commitForgetRecord(intent, approval: approval) }
        let after = try await store.recoveryStoreRevision(schema: fixture.schema)
        let row = try await fixture.read(owner)
        XCTAssertEqual(row?.revision.rawValue, 2)
        XCTAssertEqual(row?.activity, .tombstone)
        XCTAssertEqual(before, after)
        try await store.close()
    }

    func testMonotonicAndWallDeadlineLeaveRecordAndJournalUnchanged() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let record = try fixture.record(1)
        try await seed(record, in: fixture, owner: owner)
        let expired = try makeIntent(record, fixture, deadline: .init(instant: fixture.clock.now()))
        let wallExpired = try makeIntent(record, fixture, wallDeadline: .init(instant: .distantPast))
        let decision = ForgetRecordDecision()
        await fixture.expect(.deadlineExceeded) { _ = try await self.workflow(fixture, owner, decision).execute(expired) }
        let beforeWall = await decision.prompts
        XCTAssertTrue(beforeWall.isEmpty)
        await fixture.expect(.deadlineExceeded) { _ = try await owner.commitForgetRecord(wallExpired, approval: self.approve(wallExpired)) }
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, record)
        await assertNoJournal(expired, owner, fixture)
        await assertNoJournal(wallExpired, owner, fixture)
        try await store.close()
    }

    func testCancellationWhileWaitingForForegroundDecisionDoesNotWrite() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let record = try fixture.record(1)
        try await seed(record, in: fixture, owner: owner)
        let intent = try makeIntent(record, fixture)
        let gate = ForgetRecordPause()
        let forget = workflow(fixture, owner, ForgetRecordDecision { await gate.suspend() })
        let task = Task { try await forget.execute(intent) }
        await gate.waitForSuspension()
        task.cancel()
        await gate.resume()
        await fixture.expect(.cancelled) { _ = try await task.value }
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, record)
        await assertNoJournal(intent, owner, fixture)
        try await store.close()
    }

    func testDecisionAdapterCancellationIsTypedAndDoesNotWrite() async throws {
        let fixture = try InstalledRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let record = try fixture.record(1)
        try await seed(record, in: fixture, owner: owner)
        let intent = try makeIntent(record, fixture)
        let decision = ForgetRecordDecision { throw CancellationError() }
        await fixture.expect(.cancelled) { _ = try await self.workflow(fixture, owner, decision).execute(intent) }
        let row = try await fixture.read(owner)
        XCTAssertEqual(row, record)
        await assertNoJournal(intent, owner, fixture)
        try await store.close()
    }

    private func seed(_ record: InstalledApplicationRecord, in fixture: InstalledRepositoryFixture,
                      owner: AppManagementRepository, hold: InstalledArtifactHold? = nil) async throws {
        let install = try await fixture.completion(.install, owner: owner, in: record.scope)
        _ = try await owner.commitOutcome(install, installedState: fixture.observation(install, current: record),
                                           holds: hold.map { [$0] } ?? [], recovery: fixture.eventResources)
    }

    private func makeIntent(_ record: InstalledApplicationRecord, _ fixture: InstalledRepositoryFixture,
                            scope: Scope? = nil, deadline: MonotonicDeadline? = nil,
                            wallDeadline: OperationDeadline = .init(instant: .distantFuture),
                            interaction: InteractionPolicy = .foreground, operation: OperationIdentity? = nil) throws -> ForgetRecordIntent {
        let selection = try SelectionContext(scope: scope ?? record.scope, selectedApplications: [
            .installed(id: record.installedApplicationID, key: record.key, revision: record.revision)
        ], configurationRevision: .init(rawValue: 1), generations: fixture.generations, interactionPolicy: interaction,
           deadline: deadline ?? fixture.deadline)
        return try ForgetRecordIntent(selection: selection, operation: operation ?? fixture.persistence.newOperation(), wallDeadline: wallDeadline)
    }

    private func workflow(_ fixture: InstalledRepositoryFixture, _ owner: AppManagementRepository,
                          _ decisions: any DecisionPort) -> RemoveTrackedRecord {
        RemoveTrackedRecord(clock: fixture.clock, decisions: decisions, readRecord: owner.record, commit: owner.commitForgetRecord)
    }

    private func approve(_ intent: ForgetRecordIntent) throws -> AppDecisionApproval {
        let request = intent.decision
        return try AppDecisionApproval(request: request, answer: .init(requestID: request.id, operationID: request.operationID,
            attemptID: request.attemptID, generations: request.generations, choice: .approve))
    }

    private func assertNoJournal(_ intent: ForgetRecordIntent, _ owner: AppManagementRepository, _ fixture: InstalledRepositoryFixture) async {
        await fixture.expect(.invalidInput) {
            _ = try await owner.recoverySnapshot(intent.operation.operationID, scope: intent.selection.scope,
                                                  generations: intent.selection.generations, deadline: fixture.deadline)
        }
    }
}

private actor ForgetRecordDecision: DecisionPort {
    private(set) var prompts: [ForgetRecordPrompt] = []
    let choice: DecisionChoice
    let beforeAnswer: @Sendable () async throws -> Void

    init(choice: DecisionChoice = .approve, beforeAnswer: @escaping @Sendable () async throws -> Void = {}) {
        self.choice = choice
        self.beforeAnswer = beforeAnswer
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw CocoaError(.userCancelled)
    }

    func request(_ prompt: ForgetRecordPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        prompts.append(prompt)
        try await beforeAnswer()
        let request = prompt.request
        return .init(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                     generations: request.generations, choice: choice)
    }
}

private actor ForgetRecordPause {
    private var caller: CheckedContinuation<Void, Never>?
    private var witness: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation {
            caller = $0
            witness?.resume()
            witness = nil
        }
    }

    func waitForSuspension() async {
        guard caller == nil else { return }
        await withCheckedContinuation { witness = $0 }
    }

    func resume() {
        caller?.resume()
        caller = nil
    }
}
