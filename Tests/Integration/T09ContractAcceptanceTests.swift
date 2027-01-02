@_spi(PrivateStore) import ByStoreDomain
import ByStoreWorkflows
import XCTest

final class T09ContractAcceptanceTests: XCTestCase {
    func testNormalRenewalPublishesOnlyExactMisagentReadbacks() async throws {
        try await withManualRefresh { f in
            guard case .renewed(let event, let state, let confirmations) = try await f.workflow().execute(f.request) else {
                return XCTFail("Expected normal renewal")
            }
            let terminal = try XCTUnwrap(event.terminalSnapshot)
            let current = try XCTUnwrap(state.currentRecord)
            XCTAssertEqual(terminal.plan.kind, .profileRefresh)
            XCTAssertEqual(terminal.attemptID, f.request.plan.attemptID)
            XCTAssertEqual(terminal.effects.map(\.intent.kind), Array(repeating: .profileMutation, count: 3))
            XCTAssertEqual(terminal.completion?.observedEffectIDs, Set(confirmations.map(\.receipt.effectID)))
            XCTAssertEqual(confirmations.count, f.material.targets.count)
            for (target, expected) in zip(f.material.targets, f.material.profiles) {
                let proof = try XCTUnwrap(confirmations.first { $0.binding.target == target })
                XCTAssertEqual(proof.binding.profileUUID, expected.profileUUID)
                XCTAssertEqual(proof.observation.evidence.actualDigest, expected.profileID.digest)
                XCTAssertEqual(proof.receipt.serviceGeneration?.serviceID, DeviceServiceID("com.apple.misagent"))
                XCTAssertEqual(proof.observation.evidence.level, .independentlyObserved)
                XCTAssertEqual(current.profileBindings.first { $0.target.path == target.path }, proof.binding)
            }
            XCTAssertEqual(current.signer, f.before.signer)
            XCTAssertEqual(current.artifactID, f.before.artifactID)
            XCTAssertEqual(current.manifestID, f.before.manifestID)
            XCTAssertEqual(current.installedAt, f.before.installedAt)
            let main = try XCTUnwrap(f.material.targets.firstIndex { $0.path == f.before.mainBundlePath })
            XCTAssertEqual(current.expiresAt, f.material.profiles[main].expiresAt)
            let allowed = Set(["selection-read", "installed-read", "identity-read", "material-read", "certificate-status",
                               "renewal-start", "profile-prepare", "profile-install", "profile-readback", "drain", "publish"])
            XCTAssertTrue(Set(f.events).isSubset(of: allowed))
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 3)
            XCTAssertEqual(f.events.filter { $0 == "publish" }.count, 1)
            let saved = try await f.read()
            XCTAssertEqual(saved, current)
        }
    }

    func testExtensionUUIDCannotAuthorizeDeliveryToTheMainTarget() async throws {
        try await withRenewal { f in
            var deliveries = f.prepared.deliveries
            let main = try XCTUnwrap(deliveries.firstIndex { $0.binding.target.path == f.before.mainBundlePath })
            let other = try XCTUnwrap(deliveries.first { $0.binding.target.path != f.before.mainBundlePath })
            let old = deliveries[main]
            XCTAssertNotEqual(old.binding.profileUUID, other.binding.profileUUID)
            let mismatched = try InstalledProfileBinding(scope: old.binding.scope, application: old.binding.application,
                device: old.binding.device, target: old.binding.target, profileID: old.binding.profileID,
                profileUUID: other.binding.profileUUID, identity: old.binding.identity,
                certificateID: old.binding.certificateID, revision: old.binding.revision)
            deliveries[main] = .init(candidate: old.candidate, binding: mismatched, command: old.command,
                lease: old.lease, effect: old.effect)
            let candidate = ProfileOnlyRenewal.Prepared(profiles: f.prepared.profiles, deliveries: deliveries)
            guard case .recoveryRequired(let recovery) = try await f.workflow(prepared: candidate).execute(f.request) else {
                return XCTFail("Expected the foreign profile UUID to fail admission")
            }
            XCTAssertEqual(recovery.primary.code, .staleGeneration)
            XCTAssertTrue(recovery.confirmed.isEmpty)
            XCTAssertNil(recovery.publication)
            XCTAssertEqual(f.events, Array(repeating: "drain", count: deliveries.count))
            let saved = try await f.read()
            XCTAssertEqual(saved, f.before)
        }
    }

    func testPartialReadbackCarriesItsOwnProfileDateAndPreservesSavedDates() async throws {
        try await withManualRefresh(.lostSecond) { f in
            guard case .recoveryRequired(let recovery, signerBlocker: nil) = try await f.workflow().execute(f.request) else {
                return XCTFail("Expected partial evidence and an unresolved original attempt")
            }
            let only = try XCTUnwrap(recovery.confirmed.first)
            XCTAssertEqual(recovery.confirmed.count, 1)
            let target = try XCTUnwrap(f.material.targets.firstIndex(of: only.binding.target))
            let expected = f.material.profiles[target]
            XCTAssertEqual(only.profile.expiresAt, expected.expiresAt)
            XCTAssertEqual(only.binding.profileUUID, expected.profileUUID)
            XCTAssertEqual(only.observation.evidence.actualDigest, expected.profileID.digest)
            XCTAssertEqual(recovery.journal.attemptID, f.request.plan.attemptID)
            XCTAssertTrue(recovery.journal.hasUnresolvedEffects)
            XCTAssertNil(recovery.publication)
            XCTAssertEqual(f.events.filter { $0 == "profile-install" }.count, 2)
            let saved = try await f.read()
            XCTAssertEqual(saved, f.before)
            XCTAssertEqual(saved?.expiresAt, f.before.expiresAt)
            XCTAssertEqual(saved?.lastRefreshAt, f.before.lastRefreshAt)
            XCTAssertFalse(String(reflecting: recovery.primary).contains("private-refresh-misagent"))
        }
    }
}
