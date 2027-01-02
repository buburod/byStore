@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import XCTest

final class BSTVAL0019Tests: XCTestCase {
    func testChangedSignerOffersAnIndependentResignWithoutAdmission() async throws {
        try await withManualRefresh(.changedSigner) { f in
            let before = try await f.store.recoveryStoreRevision(schema: f.material.schema)
            let worker = f.workflow()
            guard case .blocked(.signerChanged, repair: .offered(let offer)) = try await worker.execute(f.request) else {
                return XCTFail("Expected an explicit full-resign offer")
            }
            let answer = DecisionAnswer(requestID: offer.decision.id, operationID: offer.decision.operationID,
                attemptID: offer.decision.attemptID, generations: offer.decision.generations, choice: .approve)
            let chosen = try await worker.selectRepair(offer, answer: answer)
            let plan = try XCTUnwrap(chosen)
            XCTAssertEqual(plan.command, .fullResign)
            XCTAssertEqual(plan.expectedInstalledApplications, f.request.plan.expectedInstalledApplications)
            XCTAssertEqual(offer.target.revision, f.before.revision)
            XCTAssertNotEqual(plan.operationID, f.request.plan.operationID)
            XCTAssertNotEqual(plan.attemptID, f.request.plan.attemptID)
            XCTAssertNotEqual(plan.operationPlan.requestID, f.request.plan.operationPlan.requestID)
            let forbidden = Set(["renewal-start", "profile-prepare", "profile-install", "publish", "unexpected-identity-effect"])
            XCTAssertTrue(forbidden.isDisjoint(with: f.events))
            let saved = try await f.read()
            let after = try await f.store.recoveryStoreRevision(schema: f.material.schema)
            XCTAssertEqual(saved, f.before)
            XCTAssertEqual(after, before)
            for value in [String(reflecting: offer), String(reflecting: plan)] {
                XCTAssertFalse(value.contains(f.before.key.effectiveBundleID.rawValue))
            }
        }
    }

    func testDigestMismatchAndAcknowledgementOnlyNeverPublishOrAdvance() async throws {
        let cases: [(ManualRefreshFixture.Mode, FailureCode)] = [
            (.wrongReadbackDigest, .integrityFailure), (.acknowledgementOnly, .unknownOutcome),
        ]
        for (mode, code) in cases {
            try await withManualRefresh(mode) { f in
                guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                    return XCTFail("Expected an unresolved profile mutation")
                }
                XCTAssertEqual(recovery.primary.code, code)
                XCTAssertTrue(recovery.confirmed.isEmpty)
                XCTAssertNil(recovery.publication)
                XCTAssertTrue(recovery.journal.hasUnresolvedEffects)
                XCTAssertEqual(recovery.journal.plan, f.request.plan.operationPlan)
                XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 1)
                XCTAssertEqual(Set(f.runtime.drainedLeases).count, f.material.targets.count)
                let saved = try await f.read()
                XCTAssertEqual(saved, f.before)
            }
        }
    }
}
