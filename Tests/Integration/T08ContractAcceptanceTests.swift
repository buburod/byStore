@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import Foundation
import XCTest

final class T08ContractAcceptanceTests: XCTestCase {
    func testRestartAfterSubmitOrAcknowledgementKeepsTheOriginalInstallUnresolved() async throws {
        for acknowledgement in [nil, EffectCertainty.confirmed, .partial] {
            let f = try InstalledRepositoryFixture()
            defer { f.persistence.cleanup() }
            let first = try await f.open()
            let writer = try f.owner(first)
            let (original, _) = try await installOriginal(f, store: first, writer: writer)
            let sent = try await f.submitted(.update, owner: writer)
            let effect = try XCTUnwrap(sent.effects.first?.intent)
            let checkpoint: OperationSnapshot
            if let acknowledgement {
                checkpoint = try await f.advance(sent, .effectAcknowledged(
                    f.acknowledgement(sent, certainty: acknowledgement), attemptID: sent.attemptID), owner: writer)
            } else {
                checkpoint = sent
            }
            try await first.close()

            let reopened = try await f.open()
            let reader = try f.owner(reopened)
            let atRestart = try await reopened.recoveryStoreRevision(schema: f.schema)
            let resumed = try await reader.recoverySnapshot(sent.operationID, scope: f.scope,
                generations: f.generations, deadline: f.deadline)
            XCTAssertEqual(resumed, checkpoint)
            XCTAssertEqual(resumed.plan.requestID, sent.plan.requestID)
            XCTAssertEqual(resumed.attemptID, sent.attemptID)
            XCTAssertEqual(resumed.effects.map(\.intent), [effect])
            XCTAssertTrue(resumed.hasUnresolvedEffects)
            XCTAssertNil(resumed.completion)

            let claimed = OperationCommitReceipt(operationID: sent.operationID, attemptID: sent.attemptID,
                planVersion: sent.plan.version, observedEffectIDs: [effect.effectID],
                outcomeDigest: try f.digest(6), committedAt: f.date)
            let falseSuccess = f.event(resumed, .transition(to: .succeeded, evidence: .committed(claimed, at: f.clock.now())))
            await f.expect(.unknownOutcome, privateValues: [f.key.effectiveBundleID.rawValue, sent.operationID.rawValue.uuidString]) {
                _ = try OperationReducer().reduce(resumed, falseSuccess)
            }
            let resubmit = f.event(resumed, .effectSubmitted(effectID: effect.effectID, attemptID: resumed.attemptID, at: f.clock.now()))
            await f.expect(.staleGeneration) { _ = try OperationReducer().reduce(resumed, resubmit) }

            let current = try await f.read(reader)
            let afterRefusals = try await reopened.recoveryStoreRevision(schema: f.schema)
            XCTAssertEqual(current, original)
            XCTAssertEqual(afterRefusals, atRestart)
            try await reopened.close()
        }
    }

    func testTerminalSaveCutsReopenSlotReceiptAndResourceHoldsTogether() async throws {
        let cases: [(fault: PrivateStoreFault, persisted: Bool)] = [
            (.saveFailedBeforeCommit, false), (.failAfterOutboxWrite, false), (.unknownAfterSave, true),
        ]
        for cut in cases {
            let f = try InstalledRepositoryFixture()
            defer { f.persistence.cleanup() }
            let store = try await f.open()
            let writer = try f.owner(store)
            let (original, originalHold) = try await installOriginal(f, store: store, writer: writer)
            let update = try await f.artifact(2, store: store)
            let replacement = try f.record(2, hold: update)
            let terminal = try await f.completion(.update, owner: writer)
            let proposed = try f.observation(terminal, current: replacement, prior: original)
            let before = try await store.recoveryStoreRevision(schema: f.schema)
            await store.armFaultForTesting(cut.fault)
            if cut.persisted {
                let lost = try await writer.commitOutcome(terminal, installedState: proposed, holds: [update, originalHold], recovery: f.eventResources)
                guard case .unknown(let failure) = lost.outcome else { return XCTFail("Expected lost save acknowledgement") }
                XCTAssertEqual(failure.effectCertainty, .unknown)
            } else {
                await f.expect(.persistenceFailure) {
                    _ = try await writer.commitOutcome(terminal, installedState: proposed, holds: [update, originalHold], recovery: f.eventResources)
                }
            }
            try await store.close()

            let reopened = try await f.open()
            let reader = try f.owner(reopened)
            let revision = try await reopened.recoveryStoreRevision(schema: f.schema)
            let current = try await f.read(reader)
            let committed = try await reader.reconcileOutcome(terminal, installedState: proposed, deadline: f.deadline)
            XCTAssertEqual(revision.value, before.value + (cut.persisted ? 1 : 0))
            XCTAssertEqual(current, cut.persisted ? replacement : original)
            XCTAssertEqual(committed?.outcome, cut.persisted ? .outcomeCommitted(terminal, installedState: proposed) : nil)

            let inventory = try await f.artifacts(reopened).inventory(f.inventory(reopened))
            guard case .complete = inventory.end else { return XCTFail("Expected complete owner inventory") }
            let retainedFiles = Set(inventory.entries.filter { $0.holder == .appManagement }.compactMap { entry -> UUID? in
                guard case .file(let file) = entry.resource.reference else { return nil }
                return file.id
            })
            let expectedFiles: Set<UUID> = cut.persisted ? [originalHold.file.id, update.file.id] : [originalHold.file.id]
            XCTAssertEqual(retainedFiles, expectedFiles)
            let afterReadback = try await reopened.recoveryStoreRevision(schema: f.schema)
            XCTAssertEqual(afterReadback, revision)
            try await reopened.close()
        }
    }

    func testUnknownAdmissionReopensOneRequestAndRejectsChangedPlanAndGeneration() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let request = RequestID(UUID())
        let initial = try admission(f, request: request, byte: 17)
        let command = JournalCommand.admit(plan: initial.plan, initialSnapshot: initial)
        let metadata = try JournalRecoveryMetadata(operationResources: .resourceFree)
        let first = try await f.open()
        let writer = try f.owner(first)
        await first.armFaultForTesting(.unknownAfterSave)
        let lost = try await writer.persist(command, recovery: metadata)
        guard case .unknown = lost.outcome else { return XCTFail("Expected lost admission acknowledgement") }
        try await first.close()

        let reopened = try await f.open()
        let reader = try f.owner(reopened)
        let revision = try await reopened.recoveryStoreRevision(schema: f.schema)
        let duplicate = try await reader.persist(command, recovery: metadata)
        XCTAssertEqual(duplicate.outcome, .duplicate(initial))
        let changed = try admission(f, request: request, byte: 18)
        await f.expect(.userRejected, privateValues: [request.rawValue.uuidString, f.key.effectiveBundleID.rawValue]) {
            _ = try await reader.persist(.admit(plan: changed.plan, initialSnapshot: changed), recovery: metadata)
        }
        let wrongGeneration = ContextGenerations(account: f.generations.account, team: f.generations.team, device: .init(rawValue: 8))
        await f.expect(.staleGeneration, privateValues: [f.key.effectiveBundleID.rawValue]) {
            _ = try await reader.recoverySnapshot(initial.operationID, scope: f.scope, generations: wrongGeneration, deadline: f.deadline)
        }
        let recovered = try await reader.recoverySnapshot(initial.operationID, scope: f.scope,
            generations: f.generations, deadline: f.deadline)
        XCTAssertEqual(recovered, initial)
        let final = try await reopened.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(final, revision)
        try await reopened.close()
    }

    private func installOriginal(_ f: InstalledRepositoryFixture, store: PrivateStore,
                                 writer: AppManagementRepository) async throws
        -> (InstalledApplicationRecord, InstalledArtifactHold) {
        let hold = try await f.artifact(1, store: store)
        let original = try f.record(1, hold: hold)
        let terminal = try await f.completion(.install, owner: writer)
        let observed = try f.observation(terminal, current: original)
        let receipt = try await writer.commitOutcome(terminal, installedState: observed, holds: [hold], recovery: f.eventResources)
        XCTAssertEqual(receipt.outcome, .outcomeCommitted(terminal, installedState: observed))
        return (original, hold)
    }

    private func admission(_ f: InstalledRepositoryFixture, request: RequestID, byte: UInt8) throws -> OperationSnapshot {
        let operation = f.persistence.newOperation()
        let context = try FrozenContext(operationID: operation.operationID, scope: f.scope, configurationRevision: .init(rawValue: 1),
            generations: f.generations, deadline: .init(instant: f.date), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .install, context: context, requestID: request,
            version: .init(revision: 1, digest: f.digest(byte)), deadline: f.deadline)
        return try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
    }
}
