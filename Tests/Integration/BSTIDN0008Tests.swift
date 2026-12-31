import CryptoKit
import Security
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@_spi(PortalComposition) @testable import ByStoreInfrastructure

final class BSTIDN0008Tests: XCTestCase {
    @MainActor
    static func verifyPersonalTeamRevocationThroughComposition(
        _ compose: (PrivateStore, StoreSchema, IdentityCertificateRevocationRequest, ApplicationPortalTransport,
                    any IdentityCertificateRevocationPort, any MonotonicClock) throws -> any IdentityCertificateRevocationPort
    ) async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "synthetic-cert", withExtension: "der"))
        let leaf = try Data(contentsOf: url)
        for interrupted in [false, true] {
            let f = try await RevocationFixture.make(leaf: leaf, status: .active, nonexportable: false,
                omitCertificate: false, storeKey: false, program: .free, schemaVersion: 11)
            do {
                f.wire.respond { _ in .json(f.freeListing) }
                if interrupted { f.wire.setOutcome(.interrupted) }
                let revocations = try XCTUnwrap(f.inspection as? any IdentityCertificateRevocationPort)
                let portal = try compose(f.store, f.schema, f.request, f.adapter.applicationTransport, revocations, f.clock)
                let result = try await portal.revokeCertificate(f.request, interaction: .foreground)
                XCTAssertEqual(result.state, interrupted ? .unknown : .revoked)
                let submission = try XCTUnwrap(f.wire.submissions.first)
                XCTAssertEqual(submission.url.path, "/services/v1/certificates/fixture-cert")
                XCTAssertEqual(submission.methodOverride, "DELETE")
                let stored = try await f.binding()
                if interrupted { XCTAssertEqual(stored, f.initial) }
                else { XCTAssertEqual(stored.identity.lifecycleStatus, .revoked) }
                let settled = try await portal.reconcileCertificateRevocation(f.request, resolution: f.resolution)
                XCTAssertEqual(settled, result)
                XCTAssertEqual(f.wire.submissions.count, 1)
                XCTAssertEqual(f.keychain.signingAccessCount, 0)
                try await f.store.close()
                try FileManager.default.removeItem(at: f.root)
            } catch {
                try? await f.store.close()
                try? FileManager.default.removeItem(at: f.root)
                throw error
            }
        }
    }

    func testApprovedStatesRevokeWithoutSigningKeyBytesOrExportGrant() async throws {
        for status in [IdentityLifecycleStatus.active, .retainedLocalOnly] {
            try await exercise(status: status, nonexportable: status == .retainedLocalOnly) { f in
                let result = try await f.workflow.run(f.request, interaction: .foreground)
                XCTAssertEqual(result.state, .revoked)
                XCTAssertNotNil(result.claimID)
                XCTAssertNotEqual(result.portalOperation, result.operation)
                let stored = try await f.binding()
                XCTAssertEqual(stored.identity.lifecycleStatus, .revoked)
                XCTAssertEqual(stored.identity.revision, result.identity.identityRevision)
                XCTAssertEqual(stored.identity.certificate, f.initial.identity.certificate)
                XCTAssertEqual(stored.keyReference, f.initial.keyReference)
                XCTAssertEqual(stored.certificateMaterialReference, f.initial.certificateMaterialReference)
                XCTAssertEqual(stored.exportPolicy, f.initial.exportPolicy)
                XCTAssertEqual(f.keychain.signingAccessCount, 0)
                let receipt = try await f.reopened { workflow, _ in
                    try await workflow.reconcile(f.request, resolution: f.resolution)
                }
                XCTAssertEqual(receipt, result)
                XCTAssertEqual(f.wire.submissions.count, 1)
                await self.expect(.userRejected) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
            }
        }
    }

    func testPresentationEligibilityReadDoesNotRequestConsentOrReserveOrDispatch() async throws {
        for lifecycle in [IdentityLifecycleStatus.active, .retainedLocalOnly] {
            try await exercise(status: lifecycle) { f in
                let before = try await f.store.revision(for: f.request.identity.scope, generations: f.request.identity.generations)
                try await f.inspection.inspectCertificateRevocation(f.request)
                let after = try await f.store.revision(for: f.request.identity.scope, generations: f.request.identity.generations)
                let decisions = await f.decisions.requestCount()
                let fenced = try await f.isFenced()
                XCTAssertEqual(after, before)
                XCTAssertEqual(decisions, 0)
                XCTAssertFalse(fenced)
                XCTAssertEqual(f.keychain.signingAccessCount, 0)
                XCTAssertFalse(f.wire.requests.isEmpty)
                XCTAssertTrue(f.wire.submissions.isEmpty)
            }
        }
        try await exercise(program: .free) { f in
            await self.expect(.unavailable) { try await f.inspection.inspectCertificateRevocation(f.request) }
            let decisions = await f.decisions.requestCount()
            XCTAssertEqual(decisions, 0)
            XCTAssertTrue(f.wire.submissions.isEmpty)
        }
    }

    func testOtherLifecycleStatesAndMissingProtectedLeafRejectBeforePortalRead() async throws {
        for status in IdentityLifecycleStatus.allCases where !status.admitsNewCertificateRevocation {
            try await exercise(status: status) { f in
                await self.expect(.userRejected) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
                XCTAssertTrue(f.wire.requests.isEmpty)
                XCTAssertTrue(f.wire.submissions.isEmpty)
            }
        }
        try await exercise(omitCertificate: true) { f in
            await self.expect(.userRejected) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
            XCTAssertTrue(f.wire.requests.isEmpty)
        }
    }

    func testWrongCertificateStaleInventoryAndWrongSessionPurposeReject() async throws {
        try await exercise { f in
            let wrongCertificate = try CertificateID(digest: ByStoreDomain.SHA256Digest(bytes: Data(repeating: 19, count: 32)))
            let wrongLeaf = try f.selection(certificate: wrongCertificate)
            await self.expect(.staleGeneration) { _ = try await f.workflow.run(wrongLeaf, interaction: .foreground) }

            let prior = f.request.identity
            let wrongInventory = try IdentityReference(identityID: prior.identityID, scope: prior.scope,
                generations: prior.generations, inventoryRevision: IdentityInventoryRevision(rawValue: prior.inventoryRevision.rawValue + 1),
                identityRevision: prior.identityRevision)
            let stale = try f.selection(identity: wrongInventory)
            await self.expect(.staleGeneration) { _ = try await f.workflow.run(stale, interaction: .foreground) }
            let staleReport = try IdentityReference(identityID: prior.identityID, scope: prior.scope,
                generations: prior.generations, inventoryRevision: prior.inventoryRevision,
                identityRevision: IdentityRevision(rawValue: prior.identityRevision.rawValue + 1))
            let staleIdentity = try f.selection(identity: staleReport)
            await self.expect(.staleGeneration) { _ = try await f.workflow.run(staleIdentity, interaction: .foreground) }
            await f.authority.returnIncorrectPurpose()
            do {
                _ = try await f.workflow.run(f.request, interaction: .foreground)
                XCTFail("Accepted the wrong session purpose")
            } catch let failure as Failure {
                XCTAssertEqual(failure.domain, .authentication)
                XCTAssertEqual(failure.code, .staleGeneration)
            }
            XCTAssertTrue(f.wire.submissions.isEmpty)
            XCTAssertTrue(f.wire.requests.isEmpty)
        }
    }

    func testFreeOwnerCanRevokeOnlyExactStatuslessLeafOnItsOwnRoute() async throws {
        for interrupted in [false, true] {
            try await exercise(program: .free) { f in
                f.wire.respond { _ in .json(f.freeListing) }
                if interrupted { f.wire.setOutcome(.interrupted) }
                let result = try await f.workflow.run(f.request, interaction: .foreground)
                XCTAssertEqual(result.state, interrupted ? .unknown : .revoked)
                let reads = f.wire.requests
                XCTAssertEqual(reads.count, 2)
                XCTAssertEqual(Set(reads.map(\.id)).count, 2)
                XCTAssertTrue(reads.allSatisfy {
                    $0.url.absoluteString == "https://developerservices2.apple.com/services/v1/certificates"
                        && $0.methodOverride == "GET"
                })
                let submission = try XCTUnwrap(f.wire.submissions.first)
                XCTAssertEqual(submission.url.absoluteString,
                               "https://developerservices2.apple.com/services/v1/certificates/fixture-cert")
                XCTAssertEqual(submission.methodOverride, "DELETE")
                let decisions = await f.decisions.requestCount()
                XCTAssertEqual(decisions, 1)
                let stored = try await f.binding()
                if interrupted { XCTAssertEqual(stored, f.initial) }
                else { XCTAssertEqual(stored.identity.lifecycleStatus, .revoked) }
                XCTAssertEqual(stored.keyReference, f.initial.keyReference)
                XCTAssertEqual(f.keychain.signingAccessCount, 0)
                let recovered = try await f.reopened { workflow, _ in
                    try await workflow.reconcile(f.request, resolution: f.resolution)
                }
                XCTAssertEqual(recovered, result)
                XCTAssertEqual(f.wire.submissions.count, 1)
            }
        }
    }

    func testFreeStatusSubstitutionAfterConsentClosesWithoutDispatch() async throws {
        try await exercise(program: .free) { f in
            f.wire.respond { _ in .json(f.freeListing) }
            await f.decisions.afterApproval {
                f.wire.respond { _ in .json(f.freeListing.replacingOccurrences(
                    of: "\"certificateContent\"", with: "\"status\":null,\"certificateContent\"")) }
            }
            let result = try await f.workflow.run(f.request, interaction: .foreground)
            XCTAssertEqual(result.state, .notDispatched)
            XCTAssertTrue(f.wire.submissions.isEmpty)
            let stored = try await f.binding()
            XCTAssertEqual(stored, f.initial)
        }
    }

    func testWrongRemoteIdentifierAndUnexpectedFreeStatusAreUnavailableBeforeReservation() async throws {
        try await exercise { f in
            let wrong = try PortalResourceKey(accountTeam: f.request.resource.accountTeam,
                                              kind: .certificate, resourceID: "different-fixture-id")
            let selection = try f.selection(resource: wrong)
            do {
                _ = try await f.workflow.run(selection, interaction: .foreground)
                XCTFail("Retargeted the selected certificate")
            } catch let failure as Failure {
                XCTAssertFalse(String(reflecting: failure).contains("different-fixture-id"))
            }
            XCTAssertTrue(f.wire.submissions.isEmpty)
            let fence = try await f.isFenced()
            XCTAssertFalse(fence)
        }
        try await exercise(program: .free) { f in
            await self.expect(.unavailable) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
            XCTAssertTrue(f.wire.submissions.isEmpty)
            let fence = try await f.isFenced()
            XCTAssertFalse(fence)
            let stored = try await f.binding()
            XCTAssertEqual(stored, f.initial)
        }
    }

    func testDecisionRefusalSubstitutionAndExpiryCannotDispatch() async throws {
        try await exercise { f in
            await f.decisions.respond(.reject)
            await self.expect(.userRejected) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
            await f.decisions.respond(.substitute)
            await self.expect(.staleGeneration) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
            let expired = try f.selection(deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1)))
            await self.expect(.deadlineExceeded) { _ = try await f.workflow.run(expired, interaction: .foreground) }
            XCTAssertTrue(f.wire.submissions.isEmpty)
            let fence = try await f.isFenced()
            XCTAssertFalse(fence)
        }
    }

    func testChangedFreshObservationProvesNonDispatchAndClosesExactReservation() async throws {
        try await exercise { f in
            await f.decisions.afterApproval {
                f.wire.respond { _ in .json(#"{"data":[]}"#) }
            }
            let result = try await f.workflow.run(f.request, interaction: .foreground)
            XCTAssertEqual(result.state, .notDispatched)
            XCTAssertNil(result.claimID)
            XCTAssertTrue(f.wire.submissions.isEmpty)
            let fence = try await f.isFenced()
            XCTAssertFalse(fence)
            let record = try await f.reopened { workflow, _ in
                try await workflow.reconcile(f.request, resolution: f.resolution)
            }
            XCTAssertEqual(record, result)
            let stored = try await f.binding()
            XCTAssertEqual(stored, f.initial)
        }
    }

    func testPreReservationSaveFailurePublishesNoEffectOrFence() async throws {
        try await exercise { f in
            await f.decisions.afterApproval { await f.store.armFaultForTesting(.saveFailedBeforeCommit) }
            await self.expect(.persistenceFailure) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
            XCTAssertTrue(f.wire.submissions.isEmpty)
            let fenced = try await f.isFenced()
            XCTAssertFalse(fenced)
            let stored = try await f.binding()
            XCTAssertEqual(stored, f.initial)
        }
    }

    func testRemoteOutcomesDoNotConvertUnknownIntoRejectionOrSuccess() async throws {
        let cases: [(WireFixtureReply, IdentityCertificateRevocationResult.State, Bool)] = [
            (.json(#"{"resultCode":-42}"#), .confirmedRejection, false),
            (.interrupted, .unknown, true),
            (.json(#"{"resultCode":7}"#), .partial, true),
            (.json(#"{"resultCode":0,"resultCode":0}"#), .unknown, true),
        ]
        for (reply, expected, protection) in cases {
            try await exercise { f in
                f.wire.setOutcome(reply)
                let outcome = try await f.workflow.run(f.request, interaction: .foreground)
                XCTAssertEqual(outcome.state, expected)
                let current = try await f.binding()
                XCTAssertEqual(current, f.initial)
                let fence = try await f.isFenced()
                XCTAssertEqual(fence, protection)
                f.wire.respond { _ in .json(#"{"data":[]}"#) }
                let recovered = try await f.reopened { workflow, _ in
                    try await workflow.reconcile(f.request, resolution: f.resolution)
                }
                XCTAssertEqual(recovered, outcome)
                XCTAssertEqual(f.wire.submissions.count, 1)
            }
        }
    }

    func testWinningClaimFencesNewAndUnclaimedBorrowsAndSettledKeyRemainsUnavailable() async throws {
        try await exercise(storeKey: true) { f in
            let oldLease = try await f.borrow()
            let reply = RevocationLatch()
            f.wire.onReply { await reply.pause() }
            let running = Task { try await f.workflow.run(f.request, interaction: .foreground) }
            await reply.waitForArrival()
            let fenced = try await f.isFenced()
            XCTAssertTrue(fenced)
            await self.expect(.userRejected) { _ = try await f.borrow() }
            await self.expect(.userRejected) {
                try await f.vault.withBorrowedSecret(oldLease, authorization: f.keyAuthorization) { _ in
                    throw PortalTransportFailure.make(.invariantViolation)
                }
            }
            let stored = try await f.binding()
            XCTAssertEqual(stored.identity.lifecycleStatus, .active)
            let concurrent = try f.selection(operation: Self.operation(34))
            await self.expect(.userRejected) { _ = try await f.workflow.run(concurrent, interaction: .foreground) }
            _ = try await f.vault.vault(.release(oldLease), authorization: f.keyAuthorization)
            await reply.resume()
            let completed = try await running.value
            XCTAssertEqual(completed.state, .revoked)
            XCTAssertEqual(f.wire.submissions.count, 1)
            let released = try await f.isFenced()
            XCTAssertFalse(released)
            await self.expect(.userRejected) { _ = try await f.borrow() }

            try await f.reopened { workflow, _ in
                await self.expect(.userRejected) { _ = try await f.borrow() }
                let persisted = try await workflow.reconcile(f.request, resolution: f.resolution)
                XCTAssertEqual(persisted, completed)
            }
        }
    }

    func testConfirmedEvidenceSurvivesCancellationAndLossOfCurrentAuthority() async throws {
        try await exercise { f in
            f.wire.onReply {
                await f.authority.setAvailable(false)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let running = Task { try await f.workflow.run(f.request, interaction: .foreground) }
            let pending = try await running.value
            XCTAssertEqual(pending.state, .confirmedSuccessPendingOwner)
            let fence = try await f.isFenced()
            XCTAssertTrue(fence)
            let current = try await f.binding()
            XCTAssertEqual(current, f.initial)
            await f.authority.setAvailable(true)
            let reconciled = try await f.reopened { workflow, _ in
                try await workflow.reconcile(f.request, resolution: f.resolution)
            }
            XCTAssertEqual(reconciled.state, .revoked)
            XCTAssertEqual(reconciled.claimID, pending.claimID)
            XCTAssertEqual(f.wire.submissions.count, 1)
        }
    }

    func testFailedAndUncertainLocalSettlementReconcileByExactClaim() async throws {
        for fault in [PrivateStoreFault.saveFailedBeforeCommit, .unknownBeforeSave, .unknownAfterSave] {
            try await exercise { f in
                await f.authority.beforeLocalSettlement { await f.store.armFaultForTesting(fault) }
                let pending = try await f.workflow.run(f.request, interaction: .foreground)
                XCTAssertEqual(pending.state, .confirmedSuccessPendingOwner)
                try await f.reopened { workflow, store in
                    let current = try await f.binding(using: store)
                    let fenced = try await f.isFenced()
                    XCTAssertEqual(fenced, current.identity.lifecycleStatus != .revoked)
                    let resolved = try await workflow.reconcile(f.request, resolution: f.resolution)
                    XCTAssertEqual(resolved.state, .revoked)
                    XCTAssertEqual(resolved.claimID, pending.claimID)
                    let retry = try await workflow.reconcile(f.request, resolution: f.resolution)
                    XCTAssertEqual(retry, resolved)
                    let released = try await f.isFenced()
                    XCTAssertFalse(released)
                    XCTAssertEqual(f.wire.submissions.count, 1)
                }
            }
        }
    }

    func testUncertainRemoteOutcomeSaveCanRecoverExactReplyWithoutTransportReplay() async throws {
        try await exercise { f in
            f.wire.onReply { await f.store.armFaultForTesting(.unknownBeforeSave) }
            await self.expect(.unknownOutcome) { _ = try await f.workflow.run(f.request, interaction: .foreground) }
            // A new writer context restores admission. The retained reply is scoped to the
            // still-running owner and cannot become another network submission.
            try await f.store.close()
            _ = try await f.store.open(f.schema)
            let resolved = try await f.workflow.reconcile(f.request, resolution: f.resolution)
            XCTAssertEqual(resolved.state, .revoked)
            XCTAssertEqual(f.wire.submissions.count, 1)
        }
    }

    func testUnrelatedInventoryCommitCannotReleaseHoldAndExactReconciliationCanRebase() async throws {
        try await exercise { f in
            await f.authority.beforeLocalSettlement { try await f.advanceUnrelatedIdentityInventory() }
            let pending = try await f.workflow.run(f.request, interaction: .foreground)
            XCTAssertEqual(pending.state, .confirmedSuccessPendingOwner)
            let fenced = try await f.isFenced()
            XCTAssertTrue(fenced)
            let previous = try await f.binding()
            XCTAssertEqual(previous, f.initial)
            let resolved = try await f.workflow.reconcile(f.request, resolution: f.resolution)
            XCTAssertEqual(resolved.state, .revoked)
            XCTAssertEqual(resolved.identity.inventoryRevision.rawValue, f.request.identity.inventoryRevision.rawValue + 2)

            let unrelated = try f.selection(resource: PortalResourceKey(accountTeam: f.request.resource.accountTeam,
                kind: .certificate, resourceID: "unrelated-fixture-certificate"))
            await self.expect(.userRejected) {
                _ = try await f.workflow.reconcile(unrelated, resolution: f.resolution)
            }
            let plan = f.request.intent.planVersion
            let revisedPlan = try f.selection(plan: OperationPlanVersion(revision: plan.revision + 1, digest: plan.digest))
            await self.expect(.userRejected) {
                _ = try await f.workflow.reconcile(revisedPlan, resolution: f.resolution)
            }
            XCTAssertEqual(f.wire.submissions.count, 1)
        }
    }

    func testHistoricalReceiptCannotBeReboundToAnotherScopeGenerationAttemptOrEffect() async throws {
        try await exercise { f in
            let original = try await f.workflow.run(f.request, interaction: .foreground)
            let scope = f.request.owner
            let foreign = try AccountTeamScope(installationID: scope.installationID,
                accountID: AccountID(rawValue: UUID()), accountGeneration: AccountGeneration(rawValue: 1),
                sessionGeneration: SessionGeneration(rawValue: 2), teamID: AppleTeamID(rawValue: "OTHER-PRIVATE-TEAM"),
                teamGeneration: TeamGeneration(rawValue: 3))
            let stale = try AccountTeamScope(installationID: scope.installationID,
                accountID: scope.accountID, accountGeneration: AccountGeneration(rawValue: 4),
                sessionGeneration: SessionGeneration(rawValue: 2), teamID: XCTUnwrap(scope.teamID),
                teamGeneration: TeamGeneration(rawValue: 3))
            let foreignRequest = try f.selectionAs(foreign)
            let staleRequest = try f.selectionAs(stale)
            await self.expect(.unavailable) {
                _ = try await f.workflow.reconcile(foreignRequest, resolution: f.resolution)
            }
            for changed in [staleRequest,
                try f.selection(operation: OperationIdentity(operationID: f.request.operation.operationID,
                    attemptID: AttemptID(rawValue: UUID()))),
                try f.selection(effectID: EffectID(rawValue: UUID()))] {
                await self.expect(.userRejected) { _ = try await f.workflow.reconcile(changed, resolution:
                    IdentityCertificateRevocationResolution(owner: scope, configurationRevision: f.request.configurationRevision,
                        deadline: f.request.intent.deadline)) }
            }

            let result = try await f.workflow.reconcile(f.request, resolution: f.resolution)
            XCTAssertEqual(result, original)
            XCTAssertEqual(f.wire.submissions.count, 1)
            for diagnostic in [String(describing: f.request), String(reflecting: f.request), String(reflecting: original)] {
                XCTAssertFalse(diagnostic.contains("REVOCATION-PRIVATE-TEAM"))
                XCTAssertFalse(diagnostic.contains("fixture-cert"))
                XCTAssertFalse(diagnostic.contains(scope.accountID.rawValue.uuidString))
            }
        }
    }

    func testRetirementDeniesRevivalAndLendingAnOldBorrowWithoutRemovingMaterial() async throws {
        try await exercise(storeKey: true) { f in
            let lease = try await f.borrow()
            let keyReads = f.keychain.signingAccessCount
            let retired = try await f.workflow.run(f.request, interaction: .foreground)
            XCTAssertEqual(retired.state, .revoked)
            XCTAssertEqual(f.keychain.signingAccessCount, keyReads)
            await self.expect(.userRejected) {
                try await f.vault.withBorrowedSecret(lease, authorization: f.keyAuthorization) { _ in
                    XCTFail("The retired key must not reach a callback")
                }
            }
            await self.expect(.userRejected) { _ = try await f.attemptRevival() }
            // A legacy device-bearing scope cannot disguise the same retired physical key.
            let reference = f.initial.keyReference
            let scope = try Scope(installationID: reference.scope.installationID,
                accountID: reference.scope.accountID, teamID: reference.scope.teamID,
                deviceID: DeviceID(rawValue: UUID()))
            let legacyReference = SecretRef(id: reference.id, owner: reference.owner, purpose: reference.purpose,
                scope: scope, generations: reference.generations, protectionClass: reference.protectionClass)
            XCTAssertNil(RecoveryPhysicalResourceIdentity.from(legacyReference))
            await self.expect(.userRejected) {
                try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: scope, requireLoaded: true) {
                    try $0.validateSigningKeyAccess(legacyReference)
                }
            }
            XCTAssertEqual(f.keychain.signingAccessCount, keyReads)
            XCTAssertTrue(f.keychain.hasSigningFixture)
            let stored = try await f.binding()
            XCTAssertEqual(stored.identity.lifecycleStatus, .revoked)
            XCTAssertEqual(stored.certificateMaterialReference, f.initial.certificateMaterialReference)
            let current = try await f.workflow.reconcile(f.request, resolution: f.resolution)
            XCTAssertEqual(current, retired)
        }
    }

    func testRestartClosesOnlyExactUnclaimedReservation() async throws {
        try await exercise { f in
            await f.decisions.afterApproval { await f.store.armFaultForTesting(.unknownAfterSave) }
            let interrupted = try await f.workflow.run(f.request, interaction: .foreground)
            XCTAssertEqual(interrupted.state, .reserved)
            XCTAssertNil(interrupted.claimID)
            XCTAssertTrue(f.wire.submissions.isEmpty)
            try await f.reopened { workflow, _ in
                let before = try await f.isFenced()
                XCTAssertTrue(before)
                let resolved = try await workflow.reconcile(f.request, resolution: f.resolution)
                XCTAssertEqual(resolved.state, .notDispatched)
                XCTAssertNil(resolved.claimID)
                let after = try await f.isFenced()
                XCTAssertFalse(after)
                let lastGood = try await f.binding()
                XCTAssertEqual(lastGood, f.initial)
                XCTAssertTrue(f.wire.submissions.isEmpty)
            }
        }
    }

    func testRestartCannotTreatAnUncertainClaimAsProvenNonDispatch() async throws {
        try await exercise { f in
            await f.decisions.afterApproval {
                f.wire.onRead { _ in await f.store.armFaultForTesting(.unknownAfterSave) }
            }
            let interrupted = try await f.workflow.run(f.request, interaction: .foreground)
            XCTAssertEqual(interrupted.state, .possiblyDispatched)
            XCTAssertNotNil(interrupted.claimID)
            XCTAssertTrue(f.wire.submissions.isEmpty)
            try await f.reopened { workflow, _ in
                let resolved = try await workflow.reconcile(f.request, resolution: f.resolution)
                XCTAssertEqual(resolved, interrupted)
                let held = try await f.isFenced()
                XCTAssertTrue(held)
                await self.expect(.userRejected) { _ = try await workflow.run(f.request, interaction: .foreground) }
                XCTAssertTrue(f.wire.submissions.isEmpty)
            }
        }
    }

    func testAlreadyAdmittedSigningCallbackDrainsBeforeRevocationCanClaim() async throws {
        try await exercise(storeKey: true) { f in
            let lease = try await f.borrow()
            let decision = RevocationLatch()
            await f.decisions.afterApproval { await decision.pause() }
            let revocation = Task { try await f.workflow.run(f.request, interaction: .foreground) }
            await decision.waitForArrival()
            let callback = RevocationCallbackBarrier()
            let signing = Task.detached {
                try await f.vault.withBorrowedSecret(lease, authorization: f.keyAuthorization) { bytes in
                    XCTAssertEqual(Data(bytes), RevocationKeychain.signingFixture)
                    callback.enterAndWait()
                    XCTAssertEqual(Data(bytes), RevocationKeychain.signingFixture)
                }
            }
            guard await XCTWaiter.fulfillment(of: [callback.entered], timeout: 10) == .completed else {
                callback.open()
                await decision.resume()
                revocation.cancel()
                _ = await revocation.result
                _ = await signing.result
                XCTFail("The scoped signing callback failed to enter")
                return
            }
            await decision.resume()
            await PrivateStoreProcessGate.shared.waitForResourceDrainForTesting()
            XCTAssertTrue(f.wire.submissions.isEmpty)
            callback.open()
            try await signing.value
            let result = try await revocation.value
            XCTAssertEqual(result.state, .revoked)
            XCTAssertEqual(f.wire.submissions.count, 1)
        }
    }

    func testV10SuccessSurvivesUpgradeWithoutAcquiringM06SettlementAuthority() async throws {
        try await exercise(schemaVersion: 10, storeKey: true) { f in
            let authorization = try await f.legacyAuthorization()
            let oldJournal = PortalCertificateJournalAdmission(store: f.store, schema: f.schema, authority: f.authority)
            let historical = try await f.adapter.revokeCertificate(authorization, material: f.materialRead(), journal: oldJournal)
            XCTAssertEqual(historical.outcome, .confirmedSuccess)
            XCTAssertTrue(historical.retainsProtection)

            try await f.store.close()
            let currentSchema = try StoreSchema(id: f.schema.id, version: 11, minimumReadableVersion: 10)
            guard case .ready = try await f.store.open(currentSchema) else {
                XCTFail("Cannot open V10 evidence through V11")
                return
            }
            let currentJournal = PortalCertificateJournalAdmission(store: f.store, schema: currentSchema, authority: f.authority)
            let restored = try await currentJournal.read(authorization.identity)
            XCTAssertEqual(restored, historical)
            let bound = try await f.binding()
            XCTAssertEqual(bound, f.initial)
            let held = try await f.isFenced()
            XCTAssertTrue(held)
            await self.expect(.userRejected) { _ = try await f.borrow() }
            await self.expect(.userRejected) { _ = try await currentJournal.read(f.request) }

            try await f.store.close()
            let downgrade = try await f.store.open(f.schema)
            XCTAssertEqual(downgrade, .unsupportedSchema(actualVersion: 11))
            XCTAssertEqual(f.wire.submissions.count, 1)
        }
    }

    private func exercise(status: IdentityLifecycleStatus = .active, nonexportable: Bool = false,
                          omitCertificate: Bool = false, schemaVersion: UInt32 = 11, storeKey: Bool = false, program: AppleDeveloperProgram = .paid,
                          _ body: (RevocationFixture) async throws -> Void) async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "synthetic-cert", withExtension: "der"))
        let fixture = try await RevocationFixture.make(leaf: Data(contentsOf: url), status: status, nonexportable: nonexportable,
                                                       omitCertificate: omitCertificate, storeKey: storeKey, program: program,
                                                       schemaVersion: schemaVersion)
        do {
            try await body(fixture)
            try await fixture.store.close()
            try FileManager.default.removeItem(at: fixture.root)
        } catch {
            try? await fixture.store.close()
            try? FileManager.default.removeItem(at: fixture.root)
            throw error
        }
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await work(); XCTFail("Expected typed rejection", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("REVOCATION-PRIVATE-TEAM"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }

    fileprivate static func operation(_ id: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: UUID(uuid: (1,id,1,1,1,1,1,1,1,1,1,1,1,1,1,1))),
            attemptID: AttemptID(rawValue: UUID(uuid: (2,id,1,1,1,1,1,1,1,1,1,1,1,1,1,1))))
    }
}

private struct RevocationClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

private actor RevocationLatch {
    private var arrived = false
    private var resumed = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        arrived = true
        observers.forEach { $0.resume() }
        observers.removeAll()
        if !resumed { await withCheckedContinuation { pauseContinuation = $0 } }
    }

    func waitForArrival() async {
        if !arrived { await withCheckedContinuation { observers.append($0) } }
    }

    func resume() {
        resumed = true
        pauseContinuation?.resume()
        pauseContinuation = nil
    }
}

private final class RevocationCallbackBarrier: Sendable {
    let entered = XCTestExpectation(description: "The signing callback has entered")
    private let release = DispatchSemaphore(value: 0)

    func enterAndWait() {
        entered.fulfill()
        XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
    }

    func open() { release.signal() }
}

private actor RevocationAuthority: AccountsPort, PortalCertificateAuthorityFence {
    let signing: SessionLease
    let portal: SessionLease
    let program: AppleDeveloperProgram
    private var available = true
    private var incorrectPurpose = false
    private var localHook: (@Sendable () async throws -> Void)?
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(signing: SessionLease, portal: SessionLease, program: AppleDeveloperProgram) {
        self.signing = signing
        self.portal = portal
        self.program = program
    }

    func setAvailable(_ value: Bool) async {
        await acquire()
        available = value
        release()
    }

    func returnIncorrectPurpose() { incorrectPurpose = true }

    func beforeLocalSettlement(_ hook: @escaping @Sendable () async throws -> Void) { localHook = hook }

    func admission(_ session: SessionLease) throws -> PortalReadAuthority {
        guard available, session == portal else {
            throw PortalTransportFailure.make(.staleGeneration, scope: session.scope.scope)
        }
        return PortalReadAuthority(lease: session, configuration: ConfigurationRevision(rawValue: 0), program: program)
    }

    func lease(_ scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        guard available, scope == signing.scope else { throw PortalTransportFailure.make(.staleGeneration, scope: scope.scope) }
        switch purpose {
        case .signingIdentity: return incorrectPurpose ? portal : signing
        case .portalMutation: return portal
        default: throw PortalTransportFailure.make(.userRejected, scope: scope.scope)
        }
    }

    func withCurrent<Result: Sendable>(_ request: PortalCertificateAuthorization,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        await acquire()
        defer { release() }
        guard available, request.signingSession == signing, request.portalSession == portal else {
            throw PortalTransportFailure.make(.staleGeneration, scope: signing.scope.scope)
        }
        return try await body()
    }

    func withCurrentSigningAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        await acquire()
        defer { release() }
        guard available, session == signing else {
            throw PortalTransportFailure.make(.staleGeneration, scope: signing.scope.scope)
        }
        let hook = localHook
        localHook = nil
        try await hook?()
        return try await body()
    }

    func login(_ input: LoginInput, decisions: any DecisionPort) async throws -> AccountSnapshot { throw unavailable }
    func answerChallenge(_ challenge: ChallengeID, answer: SecretInput) async throws -> AccountChallengeProgress { throw unavailable }
    func restore(_ account: AccountID) async throws -> SessionStatus { throw unavailable }
    func selectTeam(_ membership: TeamMembershipID, expectedGeneration: UInt64) async throws { throw unavailable }
    func invalidate(_ account: AccountID, reason: SessionInvalidation) async { await setAvailable(false) }
    func switchAccount(_ account: AccountID, policy: DrainPolicy) async throws { throw unavailable }
    func stageTransfer(_ candidate: AccountTransferCandidate) async throws -> OwnerApprovedAccountBatch { throw unavailable }
    func logout(_ request: AccountLogoutRequest, decisions: any DecisionPort) async throws -> LogoutReceipt { throw unavailable }

    private var unavailable: Failure { PortalTransportFailure.make(.unavailable, scope: signing.scope.scope) }

    private func acquire() async {
        if held { await withCheckedContinuation { waiters.append($0) } }
        else { held = true }
    }

    private func release() {
        if waiters.isEmpty { held = false }
        else { waiters.removeFirst().resume() }
    }
}

private actor RevocationDecisions: DecisionPort {
    enum Response { case approve, reject, substitute }

    private var response: Response = .approve
    private var approvalHook: (@Sendable () async -> Void)?
    private var count = 0

    func requestCount() -> Int { count }

    func respond(_ response: Response) { self.response = response }
    func afterApproval(_ hook: @escaping @Sendable () async -> Void) { approvalHook = hook }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw PortalTransportFailure.make(.unavailable)
    }

    func request(_ prompt: IdentityCertificateRevocationPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        count += 1
        let request = prompt.request
        let mode = response
        let hook = approvalHook
        approvalHook = nil
        if mode == .approve { await hook?() }
        return DecisionAnswer(requestID: mode == .substitute ? DecisionID(UUID()) : request.id,
            operationID: request.operationID, attemptID: request.attemptID, generations: request.generations,
            choice: mode == .reject ? .reject : .approve)
    }
}

private final class RevocationKeyNamespace: VaultReferenceAuthority, @unchecked Sendable {
    private let namespace: VaultNamespaceBinding
    private let lock = NSLock()
    private var reference: SecretRef?

    init(namespace: VaultNamespaceBinding) { self.namespace = namespace }

    func bind(_ value: SecretRef) { lock.withLock { reference = value } }

    func expectedNamespaceBinding(for authorization: VaultScope, reference: SecretRef) throws -> VaultNamespaceBinding? {
        lock.withLock { self.reference == reference ? namespace : nil }
    }
}

private final class RevocationKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "byStore.IDN0008.fixture")
    private let lock = NSLock()
    private var records: [String: ScopedVaultKeychainRecord] = [:]
    private var signingReads = 0

    static let signingFixture = Data("synthetic signing object, never a private key".utf8)
    var signingAccessCount: Int { lock.withLock { signingReads } }
    var hasSigningFixture: Bool { lock.withLock { records.values.contains { $0.secret == Self.signingFixture } } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard records[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier, account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, synchronizable: false, accessGroup: nil)
            records[account] = ScopedVaultKeychainRecord(metadata: metadata, secret: Data(secret), attributes: attributes)
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            guard var item = records[account] else { signingReads += 1; return .failure(errSecItemNotFound) }
            if item.secret == Self.signingFixture { signingReads += 1 }
            if !includeSecret { item.secret = nil }
            return .success(item)
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock { records.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess }
    }
}

private struct RevocationFixture: Sendable {
    let root: URL
    let schema: StoreSchema
    let store: PrivateStore
    let clock: RevocationClock
    let authority: RevocationAuthority
    let decisions: RevocationDecisions
    let keychain: RevocationKeychain
    let wire: PortalFixtureWire
    let adapter: SideSignPortalAdapter
    let vault: ScopedVault
    let initial: IdentityKeyBindingRecord
    let request: IdentityCertificateRevocationRequest
    let workflow: CertificateRevocation
    let inspection: any IdentityPresentationInspectionPort
    let keyAuthorization: VaultScope
    let leaf: Data
    var freeListing: String {
        #"{"data":[{"id":"fixture-cert","type":"certificates","attributes":{"certificateContent":"\#(leaf.base64EncodedString())"}}]}"#
    }

    var resolution: IdentityCertificateRevocationResolution {
        IdentityCertificateRevocationResolution(owner: request.owner, configurationRevision: request.configurationRevision,
            deadline: request.intent.deadline)
    }

    static func make(leaf: Data, status: IdentityLifecycleStatus, nonexportable: Bool,
                     omitCertificate: Bool, storeKey: Bool, program: AppleDeveloperProgram, schemaVersion: UInt32) async throws -> Self {
        let installation = InstallationID(rawValue: UUID())
        let owner = try AccountTeamScope(installationID: installation, accountID: AccountID(rawValue: id(1)),
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            teamID: AppleTeamID(rawValue: "REVOCATION-PRIVATE-TEAM"), teamGeneration: TeamGeneration(rawValue: 3))
        let team = AccountTeamKey(accountID: owner.accountID, appleTeamID: try XCTUnwrap(owner.teamID))
        let generations = ContextGenerations(account: owner.generations.account, team: owner.generations.team)
        let clock = RevocationClock()
        let now = clock.now()
        let deadline = MonotonicDeadline(instant: try now.advanced(byNanoseconds: 120_000_000_000))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("idn-0008-" + UUID().uuidString)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: id(2)), version: schemaVersion,
                                     minimumReadableVersion: schemaVersion - 1)
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw PortalTransportFailure.make(.unavailable) }
        do {
            let resource = try PortalResourceKey(accountTeam: team, kind: .certificate, resourceID: "fixture-cert")
            let cert = try CertificateID(digest: ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: leaf))))
            let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
            let key = SigningIdentityKey(certificateID: cert, keyID: KeyID(rawValue: id(3)),
                publicKeyFingerprint: PublicKeyFingerprint(digest: digest), accountTeam: team)
            let operation = BSTIDN0008Tests.operation(4)
            let reference = SessionReference(sessionID: SessionID(rawValue: id(5)), accountID: owner.accountID,
                accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
                providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
                                                            revision: ProviderConfigurationRevision(rawValue: 1)))
            let credentials = SecretRef(id: id(6), owner: .accounts, purpose: .accountCredential,
                scope: try Scope(installationID: installation, accountID: owner.accountID),
                generations: ContextGenerations(account: owner.generations.account, session: owner.generations.session),
                protectionClass: .accountCredential)
            func lease(_ purpose: ApplePurpose, id: UInt8) throws -> SessionLease {
                try SessionLease(leaseID: Self.id(id), reference: reference, scope: owner, purpose: purpose,
                    credentialReference: credentials, deadline: deadline, issuedAt: now)
            }
            let authority = try RevocationAuthority(signing: lease(.signingIdentity, id: 7),
                portal: lease(.portalMutation, id: 8), program: program)
            let keychain = RevocationKeychain()
            let namespace = VaultNamespaceBinding.signingKeyFingerprint(key.publicKeyFingerprint)
            let namespaceAuthority = RevocationKeyNamespace(namespace: namespace)
            let vault = try ScopedVault(keychain: keychain, clock: clock, referenceAuthority: namespaceAuthority)
            let keyReference = try await vault.prepareDecodedIdentityReference(inputID: id(9), purpose: .signingKey, namespace: namespace,
                operation: operation, scope: owner.scope, generations: generations, deadline: deadline)
            namespaceAuthority.bind(keyReference)
            if storeKey {
                let receipt = try await vault.storeDecodedIdentityMaterial(RevocationKeychain.signingFixture,
                    inputID: id(9), purpose: .signingKey, namespace: namespace, operation: operation, scope: owner.scope,
                    generations: generations, deadline: deadline)
                guard case .stored(let stored) = receipt.outcome, stored == keyReference else {
                    throw PortalTransportFailure.make(.integrityFailure)
                }
            }

            var materialReference: SecretRef?
            if !omitCertificate {
                let material = try IdentityCertificateMaterialBundle(certificateID: cert, leafDER: leaf, issuerDER: nil)
                let receipt = try await vault.storeDecodedIdentityMaterial(material.encodedForVault(),
                    inputID: id(10), purpose: .identityCertificateMaterial, namespace: nil, operation: operation,
                    scope: owner.scope, generations: generations, deadline: deadline)
                guard case .stored(let stored) = receipt.outcome else { throw PortalTransportFailure.make(.integrityFailure) }
                materialReference = stored
            }
            let metadata = try CertificateMetadata(certificateID: cert, publicKeyFingerprint: key.publicKeyFingerprint,
                subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: nil,
                validity: CertificateValidity(notBefore: Date(timeIntervalSince1970: 1), notAfter: Date(timeIntervalSince1970: 2)),
                issuerTrust: .unknown, revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil))
            let report = try IdentityReport(identityID: IdentityID(rawValue: id(11)), signingKey: key, keyOwner: .team(team),
                scope: owner.scope, generations: generations, revision: IdentityRevision(rawValue: 1), lifecycleStatus: status,
                keyAvailability: storeKey ? .available : .missing, keyCorrespondence: storeKey ? .verified : .unknown,
                certificate: metadata, profileMembership: IdentityProfileMembership(status: .none, profileIDs: []),
                observedAt: Date(timeIntervalSince1970: 1))
            var binding = try IdentityKeyBindingRecord(identity: report, keyReference: keyReference,
                certificateMaterialReference: materialReference)
            func mutation(_ binding: IdentityKeyBindingRecord, id: UInt8) throws -> OwnerMutationPlan {
                try OwnerMutationPlan(id: Self.id(id), owner: .identities, operation: operation,
                    scope: owner.scope, generations: generations, deadline: deadline, mutations: [.upsert(.identityKeyBinding(binding))])
            }
            let empty = try await store.revision(for: owner.scope, generations: generations)
            let admission = try mutation(binding, id: 12)
            if materialReference == nil {
                _ = try await store.commit(.ownerChanges(admission), expectedRevision: empty)
            } else {
                _ = try await store.commitIdentityCertificateMaterialMutation(admission, expectedRevision: empty)
            }
            if nonexportable {
                let current = try await store.revision(for: owner.scope, generations: generations)
                let revised = try report.revised(to: IdentityRevision(rawValue: 2))
                binding = try IdentityKeyBindingRecord(identity: revised, keyReference: keyReference,
                    certificateMaterialReference: materialReference,
                    exportPolicy: IdentityKeyExportPolicy(state: .nonExportable, revision: 1, identity: revised, keyReference: keyReference))
                _ = try await store.commitIdentityExportPolicyMutation(mutation(binding, id: 13), expectedRevision: current)
            }

            let inventory = try await store.revision(for: owner.scope, generations: generations)
            let identity = try IdentityReference(identityID: report.identityID, scope: owner.scope, generations: generations,
                inventoryRevision: IdentityInventoryRevision(rawValue: inventory.value + 1), identityRevision: binding.identity.revision)
            let config = try SettingScope(installationID: installation)
            let intent = EffectIntent(operationID: operation.operationID, effectID: EffectID(rawValue: id(14)),
                attemptID: operation.attemptID, planVersion: OperationPlanVersion(revision: 1, digest: digest),
                kind: .portalMutation, scope: owner.scope, generations: owner.generations,
                subjectIDs: [.team(team), .certificate(cert)], desiredDigest: digest, priorDigest: digest,
                deadline: deadline, requiresObservation: true)
            let request = try IdentityCertificateRevocationRequest(identity: identity, certificateID: cert, resource: resource,
                owner: owner, configurationScope: config, configurationRevision: ConfigurationRevision(rawValue: 0), intent: intent)
            let wire = PortalFixtureWire()
            let json = "{\"data\":[{\"id\":\"fixture-cert\",\"type\":\"certificates\",\"attributes\":{\"certificateContent\":\"\(leaf.base64EncodedString())\",\"status\":\"ACTIVE\"}}]}"
            wire.respond { _ in .json(json) }
            wire.setOutcome(.json(#"{"resultCode":0}"#))
            // These codes are known to the synthetic transport only.
            let profile = PortalCertificateResponseProfile(
                route: program == .free ? .developerServices2 : .developerPortal, statuses: ["ACTIVE": .active]) { _, reply in
                guard let json = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Int] else { return .unknown }
                switch json["resultCode"] {
                case 0: return .confirmedSuccess
                case -42: return .confirmedRejection
                case 7: return .partial
                default: return .unknown
                }
            }
            let adapter = SideSignPortalAdapter(transport: wire, readAuthority: { try await authority.admission($0) },
                clock: clock, wallTime: { Date(timeIntervalSince1970: 100) }, recordID: { _ in PortalAppIDRecordID(rawValue: id(15)) },
                responseProfile: profile)
            let decisions = RevocationDecisions()
            let repository = IdentitiesRepository(store: store, schema: schema, certificateVault: vault, decisionPort: decisions,
                accounts: authority, certificateRevocation: IdentityCertificateRevocationServices(portal: adapter, authority: authority, clock: clock))
            let authorization = try VaultScope(owner: .identities, operation: operation, scope: owner.scope,
                generations: generations, allowedActions: [.borrow, .release], allowedPurposes: [.signingKey], deadline: deadline)
            return Self(root: root, schema: schema, store: store, clock: clock, authority: authority, decisions: decisions,
                keychain: keychain, wire: wire, adapter: adapter, vault: vault, initial: binding, request: request,
                workflow: CertificateRevocation(identities: repository), inspection: repository, keyAuthorization: authorization, leaf: leaf)
        } catch {
            try? await store.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func materialRead() throws -> IdentityCertificateMaterialRead {
        try IdentityCertificateMaterialRead(identity: request.identity, certificateID: request.certificateID,
                                            leafDER: leaf, issuerDER: nil)
    }

    func legacyAuthorization() async throws -> PortalCertificateAuthorization {
        let effect = request.intent
        let intent = try IdentityEffectPrecondition(operation: request.operation, effectID: effect.effectID,
            identityID: request.identity.identityID, signingKey: initial.identity.signingKey, scope: request.owner,
            revision: request.identity.identityRevision, priorStateDigest: XCTUnwrap(effect.priorDigest),
            desiredStateDigest: XCTUnwrap(effect.desiredDigest), deadline: effect.deadline)
        let signing = try await authority.lease(request.owner, purpose: .signingIdentity)
        let portal = try await authority.lease(request.owner, purpose: .portalMutation)
        let (observation, portalEffect) = try await adapter.prepareCertificateRevocation(request, intent: intent,
            material: materialRead(), signingSession: signing, portalSession: portal)
        return PortalCertificateAuthorization(consentID: Self.id(16), original: observation,
            signingSession: signing, portalSession: portal, identityEffect: effect, portalEffect: portalEffect,
            configurationScope: request.configurationScope)
    }

    func selection(certificate: CertificateID? = nil, identity: IdentityReference? = nil,
                   resource: PortalResourceKey? = nil, deadline: MonotonicDeadline? = nil,
                   operation: OperationIdentity? = nil, plan: OperationPlanVersion? = nil, effectID: EffectID? = nil) throws
    -> IdentityCertificateRevocationRequest {
        let current = request.intent
        let selected = certificate ?? request.certificateID
        let target = resource ?? request.resource
        let nextOperation = operation ?? request.operation
        let intent = EffectIntent(operationID: nextOperation.operationID, effectID: effectID ?? current.effectID,
            attemptID: nextOperation.attemptID, planVersion: plan ?? current.planVersion,
            kind: current.kind, scope: current.scope, generations: current.generations,
            subjectIDs: [.team(target.accountTeam), .certificate(selected)], desiredDigest: current.desiredDigest,
            priorDigest: current.priorDigest, deadline: deadline ?? current.deadline, requiresObservation: true)
        return try IdentityCertificateRevocationRequest(identity: identity ?? request.identity, certificateID: selected, resource: target,
            owner: request.owner, configurationScope: request.configurationScope,
            configurationRevision: request.configurationRevision, intent: intent)
    }

    func selectionAs(_ owner: AccountTeamScope) throws -> IdentityCertificateRevocationRequest {
        let identity = try IdentityReference(identityID: request.identity.identityID, scope: owner.scope,
            generations: ContextGenerations(account: owner.generations.account, team: owner.generations.team),
            inventoryRevision: request.identity.inventoryRevision, identityRevision: request.identity.identityRevision)
        let target = try PortalResourceKey(accountTeam: AccountTeamKey(accountID: owner.accountID,
            appleTeamID: XCTUnwrap(owner.teamID)), kind: .certificate, resourceID: "fixture-cert")
        let current = request.intent
        let intent = EffectIntent(operationID: current.operationID, effectID: current.effectID,
            attemptID: current.attemptID, planVersion: current.planVersion, kind: current.kind, scope: owner.scope,
            generations: owner.generations, subjectIDs: [.team(target.accountTeam), .certificate(request.certificateID)],
            desiredDigest: current.desiredDigest, priorDigest: current.priorDigest, deadline: current.deadline,
            requiresObservation: true)
        return try IdentityCertificateRevocationRequest(identity: identity, certificateID: request.certificateID,
            resource: target, owner: owner, configurationScope: request.configurationScope,
            configurationRevision: request.configurationRevision, intent: intent)
    }

    func attemptRevival() async throws {
        let current = try await binding()
        let proposed = try IdentityKeyBindingRecord(identity: initial.identity.revised(to:
            IdentityRevision(rawValue: current.identity.revision.rawValue + 1)), keyReference: current.keyReference,
            certificateMaterialReference: current.certificateMaterialReference)
        let revision = try await store.revision(for: request.identity.scope, generations: request.identity.generations)
        let plan = try OwnerMutationPlan(id: Self.id(29), owner: .identities, operation: BSTIDN0008Tests.operation(29),
            scope: request.identity.scope, generations: request.identity.generations, deadline: request.intent.deadline,
            mutations: [.upsert(.identityKeyBinding(proposed))])
        _ = try await store.commitIdentityCertificateMaterialMutation(plan, expectedRevision: revision)
    }

    func binding(using source: PrivateStore? = nil) async throws -> IdentityKeyBindingRecord {
        let current = try await (source ?? store).read(owner: .identities, key: .identity(request.identity.identityID),
            scope: request.identity.scope, generations: request.identity.generations)
        guard case .identityKeyBinding(let binding) = current else { throw PortalTransportFailure.make(.unavailable) }
        return binding
    }

    func isFenced() async throws -> Bool {
        try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: request.identity.scope, requireLoaded: true) {
            guard let resource = RecoveryPhysicalResourceIdentity.from(initial.keyReference) else {
                throw PortalTransportFailure.make(.integrityFailure)
            }
            return $0.isReserved(resource)
        }
    }

    func reopened(_ body: (CertificateRevocation, PrivateStore) async throws -> Void) async throws {
        _ = try await reopened { workflow, store in
            try await body(workflow, store)
            return true
        }
    }

    func reopened<Value>(_ body: (CertificateRevocation, PrivateStore) async throws -> Value) async throws -> Value {
        try await store.close()
        await store.simulateProcessRestartForTesting()
        guard case .ready = try await store.open(schema) else { throw PortalTransportFailure.make(.unavailable) }
        let repository = IdentitiesRepository(store: store, schema: schema, certificateVault: vault, decisionPort: decisions,
            accounts: authority, certificateRevocation: IdentityCertificateRevocationServices(portal: adapter, authority: authority, clock: clock))
        return try await body(CertificateRevocation(identities: repository), store)
    }

    func borrow() async throws -> VaultBorrowLease {
        let receipt = try await vault.vault(.borrow(initial.keyReference, operation: request.operation,
            leaseDeadline: request.intent.deadline), authorization: keyAuthorization)
        guard case .borrowed(let lease) = receipt.outcome else { throw PortalTransportFailure.make(.unavailable) }
        return lease
    }

    func advanceUnrelatedIdentityInventory() async throws {
        let original = initial.identity
        let certDigest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 44, count: 32))
        let cert = CertificateID(digest: certDigest)
        let key = SigningIdentityKey(certificateID: cert, keyID: KeyID(rawValue: Self.id(21)),
            publicKeyFingerprint: PublicKeyFingerprint(digest: certDigest), accountTeam: request.resource.accountTeam)
        let metadata = try CertificateMetadata(certificateID: cert, publicKeyFingerprint: key.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: key.accountTeam, remoteCertificateID: nil, validity: original.certificate.validity,
            issuerTrust: .unknown, revocation: original.certificate.revocation)
        let report = try IdentityReport(identityID: IdentityID(rawValue: Self.id(22)), signingKey: key, keyOwner: original.keyOwner,
            scope: original.scope, generations: original.generations, revision: IdentityRevision(rawValue: 1),
            lifecycleStatus: .unavailable, keyAvailability: .missing, keyCorrespondence: .unknown,
            certificate: metadata, profileMembership: original.profileMembership, observedAt: original.observedAt)
        let revision = try await store.revision(for: original.scope, generations: original.generations)
        let reference = SecretRef(id: Self.id(24), owner: .identities, purpose: .signingKey, scope: original.scope,
            generations: original.generations, protectionClass: .signingKey)
        let other = try IdentityKeyBindingRecord(identity: report, keyReference: reference)
        let plan = try OwnerMutationPlan(id: Self.id(23), owner: .identities, operation: BSTIDN0008Tests.operation(23),
            scope: original.scope, generations: original.generations, deadline: request.intent.deadline,
            mutations: [.upsert(.identityKeyBinding(other))])
        do {
            let receipt = try await store.commit(.ownerChanges(plan), expectedRevision: revision)
            XCTAssertEqual(receipt.disposition, .committed)
        } catch {
            XCTFail("Unrelated exact owner mutation failed: \(error)")
            throw error
        }
    }

    private static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0x94, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}
