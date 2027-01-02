@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import XCTest

final class BSTVAL0018Tests: XCTestCase {
    func testNormalRenewalAndFullResignRequireDifferentObservedEffects() async throws {
        try await withRenewal { f in
            guard case .committed(let event, let state, let confirmations) = try await f.workflow().execute(f.request) else {
                return XCTFail("Expected committed normal renewal")
            }
            let published = try XCTUnwrap(state.currentRecord)
            let terminal = try XCTUnwrap(event.terminalSnapshot)
            XCTAssertEqual(terminal.plan.kind, .profileRefresh)
            XCTAssertEqual(published.signer, f.before.signer)
            XCTAssertEqual(published.artifactID, f.before.artifactID)
            XCTAssertEqual(published.version, f.before.version)
            XCTAssertEqual(published.installedAt, f.before.installedAt)

            let expected = Dictionary(uniqueKeysWithValues: f.prepared.deliveries.map { ($0.binding.target.path, $0.binding.profileID) })
            let observed = Dictionary(uniqueKeysWithValues: confirmations.map { ($0.binding.target.path, $0.binding.profileID) })
            XCTAssertEqual(expected.count, 3)
            XCTAssertEqual(observed, expected)
            XCTAssertTrue(confirmations.allSatisfy { $0.observation.evidence.level == .independentlyObserved })
            XCTAssertEqual(terminal.completion?.observedEffectIDs, Set(confirmations.map(\.receipt.effectID)))
            let persisted = try await f.read()
            XCTAssertEqual(persisted, published)
        }

        try await withSourcePipeline(.cleanup, kind: .fullResign) { f in
            let previous = try XCTUnwrap(f.before)
            let request = try resignRequest(f, installed: previous)
            guard case .installed(let event, let state, let resources, let cleanup) =
                try await FullResign(pipeline: f.pipeline()).execute(request) else {
                return XCTFail("Cleanup failure must retain the confirmed replacement")
            }
            let published = try XCTUnwrap(state.currentRecord)
            let terminal = try XCTUnwrap(event.terminalSnapshot)
            XCTAssertEqual(terminal.plan.kind, .fullResign)
            let replacement = terminal.effects.filter { $0.intent.kind == .deviceInstall }
            XCTAssertEqual(replacement.count, 1)
            XCTAssertEqual(replacement.first?.observation?.evidence.level, .independentlyObserved)
            XCTAssertNotNil(cleanup)
            XCTAssertEqual(f.events.filter { $0 == "perform" }.count, 1)
            XCTAssertEqual(f.events.filter { $0 == "drain" }.count, 1)
            XCTAssertNotNil(resources.original)
            XCTAssertEqual(published.installedApplicationID, previous.installedApplicationID)
            XCTAssertEqual(published.artifactID, previous.artifactID)
            XCTAssertNotEqual(published.signer, previous.signer)
            let persisted = try await f.record()
            XCTAssertEqual(persisted, published)
        }
    }

    func testPartialRenewalAndUnknownReplacementRetainDifferentOriginalRecoveryInputs() async throws {
        try await withRenewal(mode: .lostSecond) { f in
            guard case .recoveryRequired(let recovery) = try await f.workflow().execute(f.request) else {
                return XCTFail("One observed profile cannot establish full renewal")
            }
            XCTAssertEqual(recovery.confirmed.count, 1)
            XCTAssertNotNil(recovery.pending)
            XCTAssertEqual(recovery.journal.operationID, f.request.plan.operationID)
            XCTAssertEqual(recovery.journal.attemptID, f.request.plan.attemptID)
            XCTAssertNil(recovery.journal.completion)
            XCTAssertTrue(recovery.journal.hasUnresolvedEffects)
            XCTAssertFalse(f.events.contains("publish"))
            let persisted = try await f.read()
            XCTAssertEqual(persisted, f.before)
        }

        try await withSourcePipeline(.lost, kind: .fullResign) { f in
            let previous = try XCTUnwrap(f.before)
            let request = try resignRequest(f, installed: previous)
            let worker = FullResign(pipeline: f.pipeline())
            guard case .recoveryRequired(let recovery) = try await worker.execute(request) else {
                return XCTFail("Unknown device outcome must retain the original installation attempt")
            }
            XCTAssertEqual(recovery.request.identity, f.material.operation)
            XCTAssertNotNil(recovery.resources.original)
            XCTAssertEqual(recovery.failure.effectCertainty, .unknown)
            let seen = f.events
            XCTAssertEqual(seen.filter { $0 == "perform" }.count, 1)
            XCTAssertFalse(seen.contains("publish"))
            do {
                _ = try await worker.execute(request)
                XCTFail("An uncertain dispatch cannot be submitted a second time")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .unavailable)
                for text in [String(describing: failure), String(reflecting: failure), String(reflecting: recovery)] {
                    XCTAssertFalse(text.contains(previous.key.effectiveBundleID.rawValue))
                    XCTAssertFalse(text.contains(f.material.operation.operationID.rawValue.uuidString))
                }
            }
            XCTAssertEqual(f.events, seen)
            let persisted = try await f.record()
            XCTAssertEqual(persisted, previous)
        }
    }

    private func resignRequest(_ f: SourcePipelineFixture, installed: InstalledApplicationRecord) throws -> FullResign.Request {
        let material = f.material
        let stage = try StageLease(id: UUID(), source: material.artifact, manifest: material.manifest,
            operation: material.operation, context: f.plan.context, deadline: material.deadline,
            stageRevision: 1, issuedAt: f.now())
        let customization = try InfoPlistCustomization.plan(stage: stage, manifest: material.manifest,
            context: f.plan.context, saved: nil, edited: nil, revision: 1, at: f.now())
        return try FullResign.Request(installed: installed, installation: f.installation(customization: customization))
    }
}
