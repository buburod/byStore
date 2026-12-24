import CryptoKit
import Foundation
import XCTest
@_spi(PortalTransport) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPOR0008Tests: XCTestCase {
    func testPinnedReadsAndLocalPagesUseExactScopeAndOneRevision() async throws {
        let f = try makeFixture()
        f.wire.respond {
            let path = $0.url.path
            if path.hasSuffix("listTeams.action") {
                return .json(#"{"resultCode":0,"teams":[{"teamId":"PRIVATE-TEAM","name":"Fixture","teamType":3}]}"#)
            }
            if path.hasSuffix("listDevices.action") {
                return .json(#"{"resultCode":0,"devices":[{"deviceId":"DEV-1","deviceNumber":"FIXTURE-UDID1","name":"Fixture A","status":"d"},{"deviceId":"DEV-2","deviceNumber":"FIXTURE-UDID2","name":"Fixture B"}]}"#)
            }
            if path.hasSuffix("listAppIds.action") {
                return .json(#"{"appIds":[{"appIdId":"APP-1","identifier":"org.example.one","name":"Fixture","features":{"APPLE_FEATURE":true}}]}"#)
            }
            if path.hasSuffix("listApplicationGroups.action") {
                return .json(#"{"applicationGroupList":[{"applicationGroup":"GRP-1","identifier":"group.org.example.one","name":"Fixture"}]}"#)
            }
            return .json(#"{"provisioningProfiles":[{"provisioningProfileId":"PRO-1","UUID":"01000000-0000-0000-0000-000000000001","dateExpire":"2030-01-01T00:00:00Z","appId":{"identifier":"org.example.one"},"deviceIds":["DEV-1"]}]}"#)
        }

        let teams = try await f.adapter.teams(f.read)
        XCTAssertEqual(teams.first?.program, .free)
        XCTAssertEqual(teams.first?.accountTeam, f.resource.accountTeam)
        let first = try await f.adapter.resources(f.query(.device, limit: 1), session: f.read)
        let next = try XCTUnwrap(first.nextPage)
        let second = try await f.adapter.resources(f.query(.device, offset: next.offset, limit: next.limit), session: f.read)
        XCTAssertEqual(first.revision, second.revision)
        XCTAssertNil(second.nextPage)
        XCTAssertEqual(first.resources.map(\.key.resourceID.rawValue), ["DEV-1"])
        XCTAssertEqual(second.resources.map(\.key.resourceID.rawValue), ["DEV-2"])
        XCTAssertEqual(f.wire.requests.count, 2)
        guard case .device(let device) = try XCTUnwrap(first.resources.first) else { return XCTFail("Expected device") }
        XCTAssertEqual(device.version, .unversioned)
        XCTAssertEqual(device.status, .disabled)

        let app = try await f.adapter.resources(f.query(.appID), session: f.read)
        guard case .appID(let appID) = try XCTUnwrap(app.resources.first) else { return XCTFail("Expected App ID") }
        XCTAssertEqual(appID.version, .unversioned)
        XCTAssertEqual(appID.capabilities.count, 1)
        let groups = try await f.adapter.resources(f.query(.appGroup), session: f.read)
        XCTAssertEqual(groups.resources.first?.key.resourceID.rawValue, "GRP-1")
        let profiles = try await f.adapter.resources(f.query(.profile), session: f.read)
        guard case .profile(let profile) = try XCTUnwrap(profiles.resources.first) else { return XCTFail("Expected profile") }
        XCTAssertEqual(profile.deviceKeys.map(\.accountTeam), [f.resource.accountTeam])
        XCTAssertEqual(profile.deviceKeys.map(\.resourceID.rawValue), ["DEV-1"])
        XCTAssertEqual(f.wire.requests.count, 5)
        for request in f.wire.requests {
            XCTAssertEqual(request.url.host, "developerservices2.apple.com")
            XCTAssertEqual(request.url.query, "clientId=XABBG36SBA")
            XCTAssertNil(request.methodOverride)
            let fields = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: request.body, format: nil
            ) as? [String: Any])
            XCTAssertEqual(fields["requestId"] as? String, request.id.rawValue.uuidString.uppercased())
            if !request.url.path.hasSuffix("listTeams.action") {
                XCTAssertEqual(fields["teamId"] as? String, "PRIVATE-TEAM")
            }
            XCTAssertFalse(String(reflecting: request).contains("PRIVATE-TEAM"))
        }
        let profileRequest = try XCTUnwrap(f.wire.requests.last)
        let profileFields = try XCTUnwrap(PropertyListSerialization.propertyList(from: profileRequest.body, format: nil)
            as? [String: Any])
        XCTAssertEqual(profileFields["includeTeamProfiles"] as? Bool, true)
    }

    func testMalformedIncompleteAndDuplicateReadsKeepLastGoodPages() async throws {
        let f = try makeFixture()
        let devices = #"{"devices":[{"deviceId":"DEV-1","deviceNumber":"FIXTURE-UDID1","name":"First"},{"deviceId":"DEV-2","deviceNumber":"FIXTURE-UDID2","name":"Second"}]}"#
        f.wire.respond { _ in .json(devices) }
        let first = try await f.adapter.resources(f.query(.device, limit: 1), session: f.read)
        let bad = [
            WireFixtureReply.json(#"{"devices":[{"deviceId":"DEV-1","deviceNumber":"X","name":"A"},{"deviceId":"DEV-1","deviceNumber":"Y","name":"B"}]}"#),
            .json(#"{"resultCode":0}"#), .json(devices, complete: false),
            .json("<plist version=\"1.0\"><dict><key>devices</key><array/><key>devices</key><array/></dict></plist>"),
            .json(devices, redirect: URL(string: "https://example.invalid/list")),
        ]
        for reply in bad {
            f.wire.respond { _ in reply }
            await expect(.integrityFailure) { _ = try await f.adapter.resources(f.query(.device), session: f.read) }
            let remaining = try await f.adapter.resources(f.query(.device, offset: 1, limit: 1), session: f.read)
            XCTAssertEqual(remaining.revision, first.revision)
            XCTAssertEqual(remaining.resources.first?.key.resourceID.rawValue, "DEV-2")
        }
        await expect(.staleGeneration) { _ = try await f.adapter.resources(f.query(.device), session: f.signing) }
    }

    func testFreeTeamMembershipCanClassifyWhenTheAlternateTeamFieldIsUnsupported() async throws {
        let f = try makeFixture(program: .free)
        f.wire.respond { _ in
            .json(#"{"resultCode":0,"teams":[{"teamId":"PRIVATE-TEAM","name":"Fixture","teamType":"alternate","type":"Individual","memberships":[{"name":"Free Provisioning"}]},{"teamId":"TEAM-OTHER","name":"Other","teamType":0,"type":"Individual"}]}"#)
        }
        let teams = try await f.adapter.teams(f.read)
        XCTAssertEqual(teams.map(\.program), [.free, .unknown])
        XCTAssertEqual(teams.first?.accountTeam, f.resource.accountTeam)
        XCTAssertTrue(f.wire.requests.allSatisfy { $0.methodOverride != "DELETE" })
    }

    func testAcknowledgedEmptyProfileInventoryDoesNotRequireAnArray() async throws {
        let f = try makeFixture(program: .free)
        for reply in [#"{"resultCode":0}"#, #"{"resultCode":0,"provisioningProfiles":null}"#] {
            f.wire.respond { _ in .json(reply) }
            let page = try await f.adapter.resources(f.query(.profile), session: f.read)
            XCTAssertEqual(page.resources, [])
            XCTAssertNil(page.nextPage)
        }
        for reply in [#"{}"#, #"{"resultCode":1}"#, #"{"resultCode":0,"provisioningProfiles":"invalid"}"#] {
            f.wire.respond { _ in .json(reply) }
            do {
                _ = try await f.adapter.resources(f.query(.profile), session: f.read)
                XCTFail("Missing acknowledgement or malformed inventory was accepted")
            } catch let failure as Failure {
                XCTAssertTrue([.backendFailure, .integrityFailure].contains(failure.code))
            }
        }
        XCTAssertTrue(f.wire.requests.allSatisfy { $0.methodOverride != "DELETE" })
    }

    func testAcknowledgedEmptyProfilePresentationIsNotEvidenceOfAbsenceForReconciliation() async throws {
        let f = try makeFixture(program: .free)
        let key = try PortalResourceKey(accountTeam: f.resource.accountTeam, kind: .profile, resourceID: "PROFILE-EXACT")
        let prior = f.intentEffect
        let intent = EffectIntent(operationID: prior.operationID, effectID: prior.effectID,
            attemptID: prior.attemptID, planVersion: prior.planVersion, kind: .portalMutation, scope: prior.scope,
            generations: prior.generations, subjectIDs: [.team(f.resource.accountTeam), key.evidenceSubject],
            desiredDigest: prior.desiredDigest, priorDigest: prior.priorDigest, deadline: prior.deadline,
            requiresObservation: true)
        f.wire.respond { _ in .json(#"{"resultCode":0}"#) }
        do {
            _ = try await f.adapter.reconcile(intent, session: f.read)
            XCTFail("An omitted inventory supplied absence evidence")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        XCTAssertEqual(f.wire.requests.count, 1)
    }

    func testSafeReadRetryCreatesNewCorrelationUnderSameDeadline() async throws {
        let f = try makeFixture()
        f.wire.failNextRead()
        f.wire.respond { _ in .json(#"{"devices":[]}"#) }
        _ = try await f.adapter.resources(f.query(.device), session: f.read)
        let requests = f.wire.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertNotEqual(requests.first?.id, requests.last?.id)
        XCTAssertEqual(requests.first?.deadline, requests.last?.deadline)

        f.wire.onRead { _ in await f.fence.invalidate() }
        await expect(.staleGeneration) { _ = try await f.adapter.resources(f.query(.device), session: f.read) }
        XCTAssertEqual(f.wire.submissions.count, 0)
    }

    func testFreeRouteReadsCannotAdmitPaidRevocationBinding() async throws {
        let f = try makeFixture(program: .free)
        f.wire.respond { _ in .json(f.certificateList(status: nil)) }
        let read = try await f.adapter.resources(f.query(.certificate), session: f.read)
        guard case .certificate(let certificate) = try XCTUnwrap(read.resources.first) else {
            return XCTFail("Expected certificate")
        }
        XCTAssertEqual(certificate.certificateID, f.material.certificateID)
        XCTAssertEqual(certificate.status, .unknown)
        XCTAssertEqual(certificate.version, .unversioned)
        XCTAssertEqual(f.wire.requests.first?.url.host, "developerservices2.apple.com")
        XCTAssertEqual(f.wire.requests.first?.methodOverride, "GET")
        await expect(.unavailable) {
            _ = try await f.adapter.observeCertificate(f.binding, resource: f.resource, material: f.material, session: f.mutate)
        }
        XCTAssertEqual(f.wire.submissions.count, 0)
    }

    func testConfirmedPortalOutcomePreservesSigningFenceUntilOwnerSettlement() async throws {
        try await withStore { f in
            let authorization = try await f.authorizedRequest()
            f.wire.setOutcome(.json(#"{"resultCode":0}"#))
            let record = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
            XCTAssertEqual(record.outcome, .confirmedSuccess)
            let owner = try await f.store.read(owner: .identities, key: .identity(f.material.identity.identityID),
                scope: f.material.identity.scope, generations: f.material.identity.generations)
            XCTAssertEqual(owner, .identityKeyBinding(f.keyBinding))
            let resource = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(f.keyBinding.keyReference))
            func verifyFence() async throws {
                let isFenced = try await PrivateStoreProcessGate.shared.withResourceAdmission(
                    scope: f.material.identity.scope, requireLoaded: true
                ) { admission in
                    admission.isReserved(resource)
                }
                XCTAssertTrue(isFenced)
            }
            XCTAssertTrue(record.retainsProtection)
            try await verifyFence()

            try await f.store.close()
            let reopened = try await f.reopen()
            let journal = PortalCertificateJournalAdmission(store: reopened, schema: f.schema, authority: f.fence)
            let replay = try await journal.read(authorization.identity)
            XCTAssertEqual(replay, record)
            try await verifyFence()
            XCTAssertEqual(f.wire.submissions.count, 1)
            try await reopened.close()
        }
    }

    func testSuccessfulHandoffPreservesIdentityAndReplaySurvivesReopening() async throws {
        try await withStore { f in
            let authorization = try await f.authorizedRequest()
            f.wire.setOutcome(.json(#"{"resultCode":0}"#))
            let result = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
            XCTAssertEqual(result.outcome, .confirmedSuccess)
            let claim = try XCTUnwrap(result.claim)
            let submitted = try XCTUnwrap(f.wire.submissions.first)
            XCTAssertEqual(submitted.id, claim.requestID)
            XCTAssertEqual(submitted.url.host, "developer.apple.com")
            XCTAssertEqual(submitted.url.path, "/services-account/v1/certificates/private-certificate")
            XCTAssertEqual(submitted.method, "POST")
            XCTAssertEqual(submitted.methodOverride, "DELETE")
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: submitted.body) as? [String: String])
            XCTAssertEqual(fields, ["urlEncodedQueryParams": "teamId=PRIVATE-TEAM"])
            let persistedIdentity = try await f.store.read(owner: .identities, key: .identity(f.material.identity.identityID),
                scope: f.material.identity.scope, generations: f.material.identity.generations)
            XCTAssertEqual(persistedIdentity, .identityKeyBinding(f.keyBinding))

            try await f.store.close()
            let reopened = try await f.reopen()
            let journal = PortalCertificateJournalAdmission(store: reopened, schema: f.schema, authority: f.fence)
            let replay = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: journal)
            XCTAssertEqual(replay, result)
            XCTAssertEqual(f.wire.submissions.count, 1)
            try await reopened.close()
        }
    }

    func testUnqualifiedEmptyMalformedAndLostRepliesNeverConfirm() async throws {
        let cases: [WireFixtureReply] = [.json("", status: 204), .json("not JSON"), .json("{}"), .interrupted]
        for reply in cases {
            try await withStore { f in
                let authorization = try await f.authorizedRequest()
                f.wire.setOutcome(reply)
                let result = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
                XCTAssertEqual(result.outcome, .unknown)
                XCTAssertTrue(result.retainsProtection)
                let revision = try await f.store.recoveryStoreRevision(schema: f.schema)
                let view = try await f.store.recoveryBindingSnapshot(schema: f.schema, expectedRevision: revision)
                XCTAssertTrue(view.exactMappedIdentities.contains(try XCTUnwrap(
                    RecoveryPhysicalResourceIdentity.from(f.keyBinding.keyReference))))

                f.wire.respond { _ in .json(#"{"data":[]}"#) }
                let observation = try await f.adapter.reconcile(authorization.portalEffect, session: f.read)
                XCTAssertEqual(observation.certainty, .unknown)
                XCTAssertEqual(observation.resources.first?.state, .absent)
                let replay = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
                XCTAssertEqual(replay, result)
                XCTAssertEqual(f.wire.submissions.count, 1)
            }
        }
    }

    func testDuplicateJSONMembersCannotConfirmRevocation() async throws {
        try await withStore { f in
            let authorization = try await f.authorizedRequest()
            f.wire.setOutcome(.json(#"{"resultCode":0,"resultCode":0}"#))
            let result = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
            XCTAssertEqual(result.outcome, .unknown)
            XCTAssertTrue(result.retainsProtection)
        }
    }

    func testAcknowledgedRejectionAndPartialRemainDistinct() async throws {
        for (wire, expected): (WireFixtureReply, PortalCertificateOutcome) in [
            (.json(#"{"resultCode":-42}"#, status: 409), .confirmedRejection),
            (.json(#"{"resultCode":7}"#), .partial)
        ] {
            try await withStore { f in
                let authorization = try await f.authorizedRequest()
                f.wire.setOutcome(wire)
                let result = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
                XCTAssertEqual(result.outcome, expected)
                XCTAssertEqual(result.retainsProtection, expected == .partial)
            }
        }
    }

    func testFreshListingRefusesRetargetingMissingStatusAndAmbiguousRows() async throws {
        for scenario in 0..<4 {
            try await withStore { f in
                let authorization = try await f.authorizedRequest()
                switch scenario {
                case 0: f.wire.respond { _ in .json(f.certificateList(id: "DIFFERENT")) }
                case 1: f.wire.respond { _ in .json(f.certificateList(status: nil)) }
                case 2: f.wire.respond { _ in .json(f.certificateList(duplicate: true)) }
                default: f.wire.respond { _ in .json(f.certificateList(followingPage: true)) }
                }
                do {
                    _ = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
                    XCTFail("Unsafe listing was accepted")
                } catch let failure as Failure {
                    XCTAssertTrue([.unavailable, .integrityFailure, .backendFailure].contains(failure.code))
                }
                XCTAssertEqual(f.wire.submissions.count, 0)
                let stored = try await f.journal.read(authorization.identity)
                XCTAssertNil(stored?.claim)
            }
        }
    }

    func testOwnerConsentAndCurrentAuthorityFenceAreRequired() async throws {
        try await withStore { f in
            let authorization = try await f.authorizedRequest()
            let substitute = PortalCertificateAuthorization(consentID: UUID(), original: authorization.original,
                signingSession: f.signing, portalSession: f.mutate, identityEffect: authorization.identityEffect,
                portalEffect: authorization.portalEffect, configurationScope: authorization.configurationScope)
            await expect(.userRejected) {
                _ = try await f.adapter.revokeCertificate(substitute, material: f.material, journal: f.journal)
            }
            let missing = try await f.journal.read(authorization.identity)
            XCTAssertNil(missing)
            f.wire.onRead { _ in await f.fence.invalidate() }
            await expect(.staleGeneration) {
                _ = try await f.adapter.revokeCertificate(authorization, material: f.material, journal: f.journal)
            }
            XCTAssertEqual(f.wire.submissions.count, 0)
        }
    }

    func testConcurrentClaimsThroughOneWriterSubmitOnce() async throws {
        try await withStore { f in
            let request = try await f.authorizedRequest()
            let reservation = try await f.journal.reserve(request)
            guard case .reserved(let record) = reservation else { return XCTFail("Expected a new reservation") }
            let fresh = try await f.adapter.observeCertificate(f.binding, resource: f.resource, material: f.material, session: f.mutate)
            let plan = try SideSignPortalAdapter.certificateRequest(route: .developerPortal,
                team: f.resource.accountTeam.appleTeamID, deadline: f.deadline, revocation: f.resource)
            let prepared = try await f.wire.prepareRevocation(plan, session: f.mutate)
            async let first = f.journal.submit(request, fresh: fresh, expected: record, prepared: prepared)
            async let second = f.journal.submit(request, fresh: fresh, expected: record, prepared: prepared)
            let results = try await [first, second]
            let claimed = results.filter { if case .submitted = $0 { return true }; return false }
            XCTAssertEqual(claimed.count, 1)
            XCTAssertEqual(f.wire.submissions.count, 1)
        }
    }

    func testPreHandoffCancellationAndDeadlineNeverSubmit() async throws {
        for expire in [false, true] {
            try await withStore { f in
                let request = try await f.authorizedRequest()
                f.wire.onRead { _ in
                    if expire { f.clock.expire() }
                    else { withUnsafeCurrentTask { $0?.cancel() } }
                }
                let run = Task { try await f.adapter.revokeCertificate(request, material: f.material, journal: f.journal) }
                await expect(expire ? .deadlineExceeded : .cancelled) { _ = try await run.value }
                XCTAssertTrue(f.wire.submissions.isEmpty)
                let record = try await f.journal.read(request.identity)
                XCTAssertNil(record?.claim)
            }
        }
    }

    func testStoreFailureBeforeClaimSuppressesHandoffAndPreservesReservation() async throws {
        try await withStore { f in
            let request = try await f.authorizedRequest()
            f.wire.onRead { _ in await f.store.armFaultForTesting(.saveFailedBeforeCommit) }
            await expect(.persistenceFailure) {
                _ = try await f.adapter.revokeCertificate(request, material: f.material, journal: f.journal)
            }
            let reservation = try await f.journal.read(request.identity)
            XCTAssertNotNil(reservation)
            XCTAssertNil(reservation?.claim)
            XCTAssertTrue(f.wire.submissions.isEmpty)
        }
    }

    func testDistinctIdentityInventoryRevisionCannotReserve() async throws {
        try await withStore { f in
            let request = try await f.authorizedRequest()
            let identity = f.material.identity
            let stale = try IdentityReference(identityID: identity.identityID, scope: identity.scope,
                generations: identity.generations, inventoryRevision: IdentityInventoryRevision(rawValue: 3),
                identityRevision: identity.identityRevision)
            let binding = try PortalCertificateRevocationBinding(intent: f.binding.intent, identityEffect: f.intentEffect,
                identity: stale, configurationRevision: f.binding.configurationRevision, operation: f.binding.operation,
                effectID: f.binding.effectID, route: .developerPortal,
                signingSession: f.signing, portalSession: f.mutate, at: f.clock.now())
            let material = try IdentityCertificateMaterialRead(identity: stale, certificateID: f.material.certificateID,
                                                                leafDER: f.material.leafDER, issuerDER: nil)
            let observation = try await f.adapter.observeCertificate(binding, resource: f.resource,
                material: material, session: f.mutate)
            let staleEffect = EffectIntent(operationID: f.binding.operation.operationID, effectID: f.binding.effectID,
                attemptID: f.binding.operation.attemptID, planVersion: request.portalEffect.planVersion,
                kind: .portalMutation, scope: f.mutate.scope.scope, generations: f.mutate.scope.generations,
                subjectIDs: request.portalEffect.subjectIDs, desiredDigest: f.desiredDigest,
                priorDigest: observation.digest.digest, deadline: f.deadline, requiresObservation: true)
            let proposed = PortalCertificateAuthorization(consentID: request.consentID, original: observation,
                signingSession: f.signing, portalSession: f.mutate, identityEffect: f.intentEffect,
                portalEffect: staleEffect, configurationScope: f.configurationScope)
            await f.fence.approve(proposed)
            await expect(.staleGeneration) { _ = try await f.journal.reserve(proposed) }
            XCTAssertTrue(f.wire.submissions.isEmpty)
        }
    }

    func testClaimWithUncertainSaveCannotSubmitOrBeReplayedAfterRestart() async throws {
        try await withStore { f in
            let request = try await f.authorizedRequest()
            f.wire.onRead { _ in await f.store.armFaultForTesting(.unknownAfterSave) }
            await expect(.unknownOutcome) {
                _ = try await f.adapter.revokeCertificate(request, material: f.material, journal: f.journal)
            }
            XCTAssertTrue(f.wire.submissions.isEmpty)
            try await f.store.close()
            let reopened = try await f.reopen()
            let journal = PortalCertificateJournalAdmission(store: reopened, schema: f.schema, authority: f.fence)
            let record = try await f.adapter.revokeCertificate(request, material: f.material, journal: journal)
            XCTAssertNotNil(record.claim)
            XCTAssertNil(record.outcome)
            XCTAssertTrue(record.retainsProtection)
            XCTAssertTrue(f.wire.submissions.isEmpty)
            try await reopened.close()
        }
    }

    func testRestartReturnsConfirmedReplyAfterUncertainSettlementSave() async throws {
        try await withStore { f in
            let request = try await f.authorizedRequest()
            f.wire.setOutcome(.json(#"{"resultCode":0}"#))
            f.wire.onReply { await f.store.armFaultForTesting(.unknownAfterSave) }
            do {
                _ = try await f.adapter.revokeCertificate(request, material: f.material, journal: f.journal)
                XCTFail("Expected pending outcome")
            } catch let pending as PortalCertificateOutcomePending {
                XCTAssertEqual(pending.evidence.verifiedOutcome, .confirmedSuccess)
            }
            try await f.store.close()
            let reopened = try await f.reopen()
            let journal = PortalCertificateJournalAdmission(store: reopened, schema: f.schema, authority: f.fence)
            let result = try await f.adapter.revokeCertificate(request, material: f.material, journal: journal)
            XCTAssertEqual(result.outcome, .confirmedSuccess)
            XCTAssertEqual(f.wire.submissions.count, 1)
            try await reopened.close()
        }
    }

    func testVerifiedReplySurvivesCancellationAndFailedDurableSave() async throws {
        try await withStore { f in
            let request = try await f.authorizedRequest()
            f.wire.setOutcome(.json(#"{"resultCode":0}"#))
            f.wire.onReply {
                await f.store.armFaultForTesting(.saveFailedBeforeCommit)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let run = Task { try await f.adapter.revokeCertificate(request, material: f.material, journal: f.journal) }
            do {
                _ = try await run.value
                XCTFail("Expected a typed pending settlement")
            } catch let pending as PortalCertificateOutcomePending {
                XCTAssertEqual(pending.evidence.verifiedOutcome, .confirmedSuccess)
                XCTAssertFalse(String(reflecting: pending).contains("private-certificate"))
                await f.fence.invalidate()
                let result = try await f.journal.reconcile(pending)
                XCTAssertEqual(result.outcome, .confirmedSuccess)
                let replay = try await f.journal.reconcile(pending)
                XCTAssertEqual(replay, result)
                XCTAssertEqual(f.wire.submissions.count, 1)
            }
        }
    }

    private func makeFixture(program: AppleDeveloperProgram = .paid) throws -> PortalTransportFixture {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "synthetic-cert", withExtension: "der"))
        return try PortalTransportFixture(leaf: Data(contentsOf: url), program: program)
    }

    private func withStore(_ body: (PortalTransportFixture) async throws -> Void) async throws {
        let f = try makeFixture()
        do {
            try await f.seed()
            try await body(f)
            try await f.store.close()
            try FileManager.default.removeItem(at: f.root)
        } catch {
            try? await f.store.close()
            try? FileManager.default.removeItem(at: f.root)
            throw error
        }
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await work(); XCTFail("Expected typed rejection", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("PRIVATE-TEAM"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

enum WireFixtureReply: Sendable {
    case json(String, status: Int = 200, complete: Bool = true, redirect: URL? = nil)
    case interrupted

    func response(for request: PortalWireRequest) throws -> PortalWireReply {
        switch self {
        case .json(let json, let status, let complete, let redirect):
            return PortalWireReply(requestID: request.id, url: redirect ?? request.url, status: status,
                                  body: Data(json.utf8), complete: complete)
        case .interrupted: throw PortalTransportFailure.make(.transportFailure)
        }
    }
}

final class PortalFixtureWire: PortalScopedTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sentReads: [PortalWireRequest] = []
    private var sentEffects: [PortalWireRequest] = []
    private var fixture: @Sendable (PortalWireRequest) -> WireFixtureReply = { _ in .interrupted }
    private var outcome: WireFixtureReply = .interrupted
    private var readHook: (@Sendable (PortalWireRequest) async -> Void)?
    private var replyHook: (@Sendable () async -> Void)?
    private var failRead = false

    var requests: [PortalWireRequest] { lock.withLock { sentReads } }
    var submissions: [PortalWireRequest] { lock.withLock { sentEffects } }
    func respond(_ fixture: @escaping @Sendable (PortalWireRequest) -> WireFixtureReply) {
        lock.withLock { self.fixture = fixture }
    }
    func setOutcome(_ outcome: WireFixtureReply) { lock.withLock { self.outcome = outcome } }
    func onRead(_ hook: @escaping @Sendable (PortalWireRequest) async -> Void) { lock.withLock { readHook = hook } }
    func onReply(_ hook: @escaping @Sendable () async -> Void) { lock.withLock { replyHook = hook } }
    func failNextRead() { lock.withLock { failRead = true } }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        let state = lock.withLock {
            sentReads.append(request)
            let value = (fixture, readHook, failRead)
            failRead = false
            return value
        }
        await state.1?(request)
        if state.2 { throw PortalTransportFailure.make(.transportFailure, retry: .safeRead) }
        return try state.0(request).response(for: request)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        PortalPreparedRevocation(requestID: request.id) {
            let (outcome, hook) = self.lock.withLock {
                self.sentEffects.append(request)
                return (self.outcome, self.replyHook)
            }
            return PortalSubmittedRevocation {
                await hook?()
                return try outcome.response(for: request)
            }
        }
    }
}

private actor PortalFixtureFence: PortalCertificateAuthorityFence {
    let signing: SessionLease
    let portal: SessionLease
    let reading: SessionLease
    let program: AppleDeveloperProgram
    private var current = true
    private var authorized: PortalCertificateJournalIdentity?
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(signing: SessionLease, portal: SessionLease, reading: SessionLease, program: AppleDeveloperProgram) {
        self.signing = signing
        self.portal = portal
        self.reading = reading
        self.program = program
    }

    func approve(_ request: PortalCertificateAuthorization) {
        authorized = request.identity
    }

    func admission(_ session: SessionLease) throws -> PortalReadAuthority {
        guard current, session == reading || session == portal else {
            throw PortalTransportFailure.make(.staleGeneration, scope: session.scope.scope)
        }
        return PortalReadAuthority(lease: session, configuration: ConfigurationRevision(rawValue: 0), program: program)
    }

    func invalidate() async {
        await acquire()
        current = false
        release()
    }

    private func acquire() async {
        if held { await withCheckedContinuation { waiting.append($0) } }
        else { held = true }
    }

    private func release() {
        if waiting.isEmpty { held = false }
        else { waiting.removeFirst().resume() }
    }

    func withCurrent<Result: Sendable>(
        _ request: PortalCertificateAuthorization,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        await acquire()
        defer { release() }
        guard current else { throw PortalTransportFailure.make(.staleGeneration, scope: request.identity.scope) }
        guard request.signingSession == signing, request.portalSession == portal, authorized == request.identity else {
            throw PortalTransportFailure.make(.userRejected, scope: request.identity.scope)
        }
        return try await body()
    }
}

private final class PortalFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { time += 1; return MonotonicInstant(uptimeNanoseconds: time) } }
    func expire() { lock.withLock { time = 20_000 } }
}

private struct PortalTransportFixture: Sendable {
    let root: URL
    let schema: StoreSchema
    let store: PrivateStore
    let journal: PortalCertificateJournalAdmission
    let adapter: SideSignPortalAdapter
    let wire: PortalFixtureWire
    let clock: PortalFixtureClock
    let fence: PortalFixtureFence
    let read: SessionLease
    let mutate: SessionLease
    let signing: SessionLease
    let deadline: MonotonicDeadline
    let binding: PortalCertificateRevocationBinding
    let intentEffect: EffectIntent
    let resource: PortalResourceKey
    let material: IdentityCertificateMaterialRead
    let keyBinding: IdentityKeyBindingRecord
    let configurationScope: SettingScope
    let desiredDigest: ByStoreDomain.SHA256Digest

    init(leaf: Data, program: AppleDeveloperProgram) throws {
        let installation = InstallationID(rawValue: UUID())
        let account = AccountID(rawValue: Self.id(1))
        let teamID = AppleTeamID(rawValue: "PRIVATE-TEAM")
        let team = AccountTeamKey(accountID: account, appleTeamID: teamID)
        let scoped = try AccountTeamScope(installationID: installation, accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            teamID: teamID, teamGeneration: TeamGeneration(rawValue: 3))
        configurationScope = try SettingScope(installationID: installation)
        let generations = ContextGenerations(account: scoped.generations.account, team: scoped.generations.team)
        let identity = try IdentityReference(identityID: IdentityID(rawValue: Self.id(2)),
            scope: scoped.scope, generations: generations, inventoryRevision: IdentityInventoryRevision(rawValue: 2),
            identityRevision: IdentityRevision(rawValue: 1))
        let certID = try CertificateID(digest: ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: leaf))))
        material = try IdentityCertificateMaterialRead(identity: identity, certificateID: certID,
            leafDER: leaf, issuerDER: nil)
        desiredDigest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let key = SigningIdentityKey(certificateID: certID, keyID: KeyID(rawValue: Self.id(3)),
            publicKeyFingerprint: PublicKeyFingerprint(digest: desiredDigest), accountTeam: team)
        resource = try PortalResourceKey(accountTeam: team, kind: .certificate, resourceID: "private-certificate")
        deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
        let reference = SessionReference(sessionID: SessionID(rawValue: Self.id(4)), accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
                                                        revision: ProviderConfigurationRevision(rawValue: 1)))
        let credentials = SecretRef(id: Self.id(5), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: installation, accountID: account),
            generations: ContextGenerations(account: scoped.generations.account, session: scoped.generations.session),
            protectionClass: .accountCredential)
        func lease(_ purpose: ApplePurpose, id: UInt8, deadline: MonotonicDeadline) throws -> SessionLease {
            try SessionLease(leaseID: Self.id(id), reference: reference, scope: scoped, purpose: purpose,
                credentialReference: credentials, deadline: deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1))
        }
        signing = try lease(.signingIdentity, id: 6, deadline: deadline)
        mutate = try lease(.portalMutation, id: 7, deadline: deadline)
        read = try lease(.portalRead, id: 8, deadline: deadline)
        let intent = try IdentityEffectPrecondition(operation: Self.operation(9), effectID: EffectID(rawValue: Self.id(11)),
            identityID: identity.identityID, signingKey: key, scope: scoped, revision: identity.identityRevision,
            priorStateDigest: desiredDigest, desiredStateDigest: desiredDigest, deadline: deadline)
        intentEffect = EffectIntent(operationID: intent.operation.operationID, effectID: intent.effectID,
            attemptID: intent.operation.attemptID, planVersion: OperationPlanVersion(revision: 1, digest: desiredDigest),
            kind: .portalMutation, scope: scoped.scope, generations: scoped.generations,
            subjectIDs: [.team(team), .certificate(certID)], desiredDigest: desiredDigest, priorDigest: desiredDigest,
            deadline: deadline, requiresObservation: true)
        binding = try PortalCertificateRevocationBinding(intent: intent, identityEffect: intentEffect, identity: identity,
            configurationRevision: ConfigurationRevision(rawValue: 0), operation: Self.operation(14),
            effectID: EffectID(rawValue: Self.id(16)), route: .developerPortal, signingSession: signing, portalSession: mutate,
            at: MonotonicInstant(uptimeNanoseconds: 2))
        let metadata = try CertificateMetadata(certificateID: certID, publicKeyFingerprint: key.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: nil,
            validity: CertificateValidity(notBefore: Date(timeIntervalSince1970: 1), notAfter: Date(timeIntervalSince1970: 2)),
            issuerTrust: .unknown, revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil))
        let report = try IdentityReport(identityID: identity.identityID, signingKey: key, keyOwner: .team(team),
            scope: scoped.scope, generations: generations, revision: identity.identityRevision, lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: metadata,
            profileMembership: IdentityProfileMembership(status: .none, profileIDs: []), observedAt: Date(timeIntervalSince1970: 1))
        keyBinding = try IdentityKeyBindingRecord(identity: report,
            keyReference: SecretRef(id: Self.id(17), owner: .identities, purpose: .signingKey, scope: scoped.scope,
                generations: generations, protectionClass: .signingKey),
            certificateMaterialReference: SecretRef(id: Self.id(18), owner: .identities, purpose: .identityCertificateMaterial,
                scope: scoped.scope, generations: generations, protectionClass: .identityCertificateMaterial))
        root = FileManager.default.temporaryDirectory.appendingPathComponent("portal-0008-" + UUID().uuidString)
        schema = try StoreSchema(id: StoreSchemaID(rawValue: Self.id(19)), version: 10, minimumReadableVersion: 9)
        let localClock = PortalFixtureClock()
        clock = localClock
        store = PrivateStore(rootURL: root, installationID: installation, clock: localClock)
        let sessionFence = PortalFixtureFence(signing: signing, portal: mutate, reading: read, program: program)
        fence = sessionFence
        journal = PortalCertificateJournalAdmission(store: store, schema: schema, authority: sessionFence)
        wire = PortalFixtureWire()
        // The confirmation codes are controlled fixture evidence. They are never offered as a
        // live Apple success or rejection contract.
        let profile = PortalCertificateResponseProfile(statuses: ["ACTIVE": .active]) { _, reply in
            guard let json = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
                  let code = json["resultCode"] as? Int else { return .unknown }
            switch code {
            case 0: return .confirmedSuccess
            case -42: return .confirmedRejection
            case 7: return .partial
            default: return .unknown
            }
        }
        adapter = SideSignPortalAdapter(transport: wire,
            readAuthority: { try await sessionFence.admission($0) }, clock: localClock,
            wallTime: { Date(timeIntervalSince1970: 100) }, recordID: { _ in PortalAppIDRecordID(rawValue: Self.id(20)) },
            responseProfile: profile)
    }

    func seed() async throws {
        guard case .ready = try await store.open(schema) else { throw PortalTransportFailure.make(.unavailable) }
        let identity = material.identity
        let expected = try await store.revision(for: identity.scope, generations: identity.generations)
        let plan = try OwnerMutationPlan(id: Self.id(21), owner: .identities, operation: Self.operation(22),
            scope: identity.scope, generations: identity.generations, deadline: deadline,
            mutations: [.upsert(.identityKeyBinding(keyBinding))])
        _ = try await store.commitIdentityCertificateMaterialMutation(plan, expectedRevision: expected)
    }

    func reopen() async throws -> PrivateStore {
        let reopened = PrivateStore(rootURL: root, installationID: read.scope.installationID, clock: clock)
        guard case .ready = try await reopened.open(schema) else { throw PortalTransportFailure.make(.unavailable) }
        return reopened
    }

    func query(_ kind: PortalResourceKind, offset: UInt32 = 0, limit: UInt16 = 20) throws -> PortalQuery {
        try PortalQuery(scope: read.scope, kind: kind, page: PortalPageRequest(offset: offset, limit: limit),
                        deadline: deadline)
    }

    func authorizedRequest() async throws -> PortalCertificateAuthorization {
        wire.respond { _ in .json(certificateList()) }
        let original = try await adapter.observeCertificate(binding, resource: resource, material: material, session: mutate)
        let effect = EffectIntent(operationID: binding.operation.operationID, effectID: binding.effectID,
            attemptID: binding.operation.attemptID, planVersion: OperationPlanVersion(revision: 1, digest: desiredDigest),
            kind: .portalMutation, scope: mutate.scope.scope, generations: mutate.scope.generations,
            subjectIDs: [.team(resource.accountTeam), resource.evidenceSubject], desiredDigest: desiredDigest,
            priorDigest: original.digest.digest, deadline: deadline, requiresObservation: true)
        let request = PortalCertificateAuthorization(consentID: Self.id(24), original: original,
            signingSession: signing, portalSession: mutate, identityEffect: intentEffect,
            portalEffect: effect, configurationScope: configurationScope)
        await fence.approve(request)
        return request
    }

    func certificateList(id: String = "private-certificate", status: String? = "ACTIVE",
                         duplicate: Bool = false, followingPage: Bool = false) -> String {
        let attributes = status.map { ",\"status\":\"\($0)\"" } ?? ""
        let item = "{\"id\":\"\(id)\",\"type\":\"certificates\",\"attributes\":{\"certificateContent\":\"\(material.leafDER.base64EncodedString())\"\(attributes)}}"
        let second = duplicate ? ",\(item.replacingOccurrences(of: id, with: "SECOND"))" : ""
        let links = followingPage ? ",\"links\":{\"next\":\"https://example.invalid/certificates?page=2\"}" : ""
        return "{\"data\":[\(item)\(second)]\(links)}"
    }

    private static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0x82, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
    private static func operation(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: id(value)), attemptID: AttemptID(rawValue: id(value + 1)))
    }
}
