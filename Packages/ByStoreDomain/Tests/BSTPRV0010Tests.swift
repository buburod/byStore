import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTPRV0010Tests: XCTestCase {
    func testPublicContractsAreSendableAndIndependentFakeConforms() async throws {
        let fixture = ProvisioningFixture()
        let request = try fixture.request()
        let plan = try fixture.plan(for: request)
        let set = try fixture.profileSet(for: plan.authorization)
        let binding = try fixture.installedBinding()
        let renewal = try fixture.renewalPlan(binding: binding)
        let input = try fixture.profileInput()
        let candidate = try ProfileCandidate(input: input, target: fixture.mainTarget, profile: fixture.profile(for: fixture.mainTarget), at: fixture.now)
        let fake: any ProvisioningPort = ProvisioningFake(
            fixture: fixture,
            plan: plan,
            profileSet: set,
            renewal: renewal,
            candidate: candidate
        )

        let returnedPlan = try await fake.plan(request, session: fixture.session())
        let returnedProfiles = try await fake.acquire(returnedPlan, session: fixture.session())
        let validation = try await fake.validate(returnedProfiles, against: returnedPlan.authorization)
        let returnedRenewal = try await fake.renew(binding, session: fixture.session())
        let returnedCandidate = try await fake.importCandidate(input, target: fixture.mainTarget)
        try await fake.assign(returnedCandidate, to: fixture.mainTarget)

        XCTAssertEqual(returnedRenewal.binding, binding)
        XCTAssertTrue(validation.isAuthorized)
        XCTAssertEqual(returnedCandidate.profileID, fixture.profile(for: fixture.mainTarget).profileID)
        requireSendable(ProvisioningPort.self)
        requireSendable(ProvisionRequest.self)
        requireSendable(ProvisionPlan.self)
        requireSendable(BundleAuthorizationPlan.self)
        requireSendable(ProfileSet.self)
        requireSendable(ProvisioningProfile.self)
        requireSendable(ProvisioningGroupAuthorization.self)
        requireSendable(ProfileTrustEvidence.self)
        requireSendable(ProfileValidation.self)
        requireSendable(ProfileRenewalPlan.self)
        requireSendable(ProfileInput.self)
        requireSendable(ProfileCandidate.self)
        requireSendable(ProvisioningReceipt.self)
        XCTAssertFalse(isCodable(ProfileInput.self))
        XCTAssertFalse(isCodable(ProfileCandidate.self))
    }

    func testRequestFreezesOwnerTargetGraphSnapshotIdentityAndAttempt() throws {
        let fixture = ProvisioningFixture()
        let request = try fixture.request(targets: [fixture.mainTarget, fixture.extensionTarget])

        XCTAssertEqual(request.scope, fixture.scope)
        XCTAssertEqual(request.operation, fixture.operation)
        XCTAssertEqual(request.targetGraph.map(\.path), [fixture.mainTarget.path, fixture.extensionTarget.path])
        XCTAssertNotEqual(request.targetGraph[0].originalBundleID.rawValue, request.targetGraph[0].effectiveBundleID.rawValue)
        XCTAssertEqual(request.portalSnapshots.first?.scope, fixture.scope)
        XCTAssertNoThrow(try request.validate(session: fixture.session(), at: fixture.now, wallClockNow: fixture.wallNow))
        XCTAssertFalse(request.description.contains(fixture.expectedDevice.rawValue))
        XCTAssertFalse(request.debugDescription.contains(fixture.identityID.rawValue.uuidString))
    }

    func testMalformedPathsBundleIDsEntitlementsAndTargetGraphAreRejected() throws {
        let fixture = ProvisioningFixture()
        XCTAssertThrowsError(try BundleRelativePath(rawValue: "Payload/../evil.app"))
        XCTAssertThrowsError(try BundleRelativePath(rawValue: "/Payload/Demo.app"))
        XCTAssertThrowsError(try BundleRelativePath(rawValue: "Payload//Demo.app"))
        XCTAssertThrowsError(try fixture.target(
            path: "Payload/Bad.app",
            original: "not a bundle id",
            effective: "com.example.bad"
        ))
        XCTAssertThrowsError(try ProvisioningEntitlement(key: "bad key", value: .boolean(true)))
        XCTAssertThrowsError(try ProvisioningEntitlements(entries: [
            try ProvisioningEntitlement(key: "com.example.flag", value: .boolean(true)),
            try ProvisioningEntitlement(key: "com.example.flag", value: .boolean(false))
        ]))
        XCTAssertThrowsError(try ProvisioningEntitlements(entries: [
            try ProvisioningEntitlement(key: "com.example.list", value: .strings(Array(repeating: String(repeating: "x", count: 1_024), count: 100)))
        ]))
        XCTAssertThrowsError(try fixture.request(targets: [fixture.mainTarget, fixture.foreignExtensionTarget]))
        XCTAssertThrowsError(try fixture.request(targets: [fixture.extensionTarget]))
    }

    func testRequestRequiresEnabledRegisteredDeviceAndMatchingOwnerGenerations() throws {
        let fixture = ProvisioningFixture()
        let disabledSnapshot = try fixture.deviceSnapshot(status: .disabled)
        XCTAssertThrowsError(try fixture.request(portalSnapshots: [disabledSnapshot])) {
            XCTAssertEqual(($0 as? Failure)?.code, .integrityFailure)
        }

        let otherAccountScope = try fixture.teamScope(account: ProvisioningFixture.accountID(71))
        let foreignSnapshot = try fixture.deviceSnapshot(scope: otherAccountScope)
        XCTAssertThrowsError(try fixture.request(portalSnapshots: [foreignSnapshot])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let foreignGroup = try ProvisioningGroupAuthorization(
            accountTeam: AccountTeamKey(accountID: ProvisioningFixture.accountID(76), appleTeamID: fixture.teamID),
            identifier: fixture.appGroup.identifier
        )
        let foreignGroupTarget = try fixture.target(
            path: "Payload/Demo.app",
            original: "com.example.demo",
            effective: "com.byStore.demo",
            groups: [foreignGroup]
        )
        XCTAssertThrowsError(try fixture.request(targets: [foreignGroupTarget])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let staleContext = try fixture.context(teamGeneration: 77)
        XCTAssertThrowsError(try fixture.request(context: staleContext)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongTeamIdentity = try fixture.identitySelection(team: AppleTeamID(rawValue: "OTHERTEAM"))
        XCTAssertThrowsError(try fixture.request(identity: wrongTeamIdentity)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongAttemptContext = try fixture.context(operationID: OperationID(rawValue: ProvisioningFixture.uuid(72)))
        XCTAssertThrowsError(try fixture.request(context: wrongAttemptContext)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testSessionPurposeOwnerGenerationsDeadlineAndCancellationAreTyped() async throws {
        let fixture = ProvisioningFixture()
        let request = try fixture.request()
        XCTAssertNoThrow(try request.validate(session: fixture.session(), at: fixture.now, wallClockNow: fixture.wallNow))

        XCTAssertThrowsError(try request.validate(
            session: fixture.session(purpose: .portalMutation), at: fixture.now, wallClockNow: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try request.validate(
            session: fixture.session(deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 150))),
            at: fixture.now,
            wallClockNow: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try request.validate(
            session: fixture.session(), at: MonotonicInstant(uptimeNanoseconds: 800), wallClockNow: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try request.validate(session: fixture.session(), at: fixture.now, wallClockNow: fixture.wallNow)
                return nil as Failure?
            } catch let failure as Failure {
                return failure
            } catch {
                return nil as Failure?
            }
        }.value
        XCTAssertEqual(cancelled?.code, .cancelled)
    }

    func testProfileSetMapsExactBundlePathsAndCompatibilityIsPerTarget() throws {
        let fixture = ProvisioningFixture()
        let request = try fixture.request(targets: [fixture.mainTarget, fixture.extensionTarget])
        let plan = try fixture.plan(for: request)
        let set = try fixture.profileSet(for: plan.authorization, targets: request.targetGraph)

        XCTAssertEqual(set.assignments.count, 2)
        XCTAssertEqual(set.profile(for: fixture.mainTarget.path)?.profileID, fixture.profile(for: fixture.mainTarget).profileID)
        XCTAssertNil(set.profile(for: try BundleRelativePath(rawValue: "Payload/Missing.app")))
        let validation = try ProfileValidation.evaluate(set, against: plan.authorization, at: fixture.wallNow)
        XCTAssertTrue(validation.isAuthorized)
        XCTAssertEqual(validation.targets.map(\.targetPath), request.targetGraph.map(\.path))
    }

    func testProfileValidationRejectsExpiryDeviceCertificateBundleEntitlementGroupAndCapabilityMismatch() throws {
        let fixture = ProvisioningFixture()
        let request = try fixture.request()
        let plan = try fixture.plan(for: request)
        let expired = fixture.profile(
            for: fixture.mainTarget,
            expiresAt: fixture.wallNow.addingTimeInterval(-1),
            devices: [],
            certificateIDs: [CertificateID(digest: ProvisioningFixture.digest(99))],
            bundlePattern: .exact(EffectiveBundleID(rawValue: "com.other.app")),
            groups: [],
            capabilities: [],
            entitlements: try ProvisioningEntitlements(entries: [])
        )
        let set = try fixture.profileSet(for: plan.authorization, assignments: [
            BundleProfileAssignment(targetPath: fixture.mainTarget.path, profile: expired)
        ])

        let result = try ProfileValidation.evaluate(set, against: plan.authorization, at: fixture.wallNow)
        XCTAssertFalse(result.isAuthorized)
        XCTAssertEqual(Set(result.targets[0].issues), Set([
            .expired, .wrongDevice, .wrongCertificate, .bundleIdentifierMismatch,
            .missingEntitlement, .missingAppGroup, .unsupportedCapability
        ]))
    }

    func testProfileSetRejectsForeignOwnerAndStalePlanOrAttempt() throws {
        let fixture = ProvisioningFixture()
        let request = try fixture.request()
        let plan = try fixture.plan(for: request)
        let set = try fixture.profileSet(for: plan.authorization)
        let changedRevision = BundleAuthorizationPlan(request: request, planRevision: fixture.profilePlanDigest(11))

        XCTAssertThrowsError(try ProfileValidation.evaluate(set, against: changedRevision, at: fixture.wallNow)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let foreignProfile = fixture.profile(
            for: fixture.mainTarget,
            accountTeam: AccountTeamKey(accountID: ProvisioningFixture.accountID(73), appleTeamID: fixture.teamID),
            groups: []
        )
        XCTAssertThrowsError(try fixture.profileSet(for: plan.authorization, assignments: [
            BundleProfileAssignment(targetPath: fixture.mainTarget.path, profile: foreignProfile)
        ])) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let otherAttempt = OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: AttemptID(rawValue: ProvisioningFixture.uuid(74))
        )
        let wrongReceipt = try ProvisioningReceipt(
            operation: otherAttempt,
            scope: fixture.scope,
            outcome: .noEffect,
            certainty: .unavailable,
            recovery: .none
        )
        XCTAssertThrowsError(try ProfileSet(
            scope: fixture.scope,
            operation: fixture.operation,
            planRevision: plan.authorization.planRevision,
            revision: 2,
            assignments: set.assignments,
            receipt: wrongReceipt
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testMutationReceiptBindsEveryEffectToOperationAttemptAndRecoveryState() throws {
        let fixture = ProvisioningFixture()
        let intent = fixture.effectIntent()
        let effect = fixture.effectReceipt(intent: intent, certainty: .confirmed)
        let observation = fixture.effectObservation(intent: intent)
        let receipt = try ProvisioningReceipt(
            operation: fixture.operation,
            scope: fixture.scope,
            outcome: .confirmed,
            certainty: .confirmed,
            recovery: .none,
            intents: [intent],
            effects: [effect],
            observations: [observation]
        )
        XCTAssertFalse(receipt.requiresReconciliation)

        let wrongAttemptIntent = fixture.effectIntent(operation: OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: AttemptID(rawValue: ProvisioningFixture.uuid(75))
        ))
        XCTAssertThrowsError(try ProvisioningReceipt(
            operation: fixture.operation,
            scope: fixture.scope,
            outcome: .unknown,
            certainty: .unknown,
            recovery: .retainLastGoodAndReconcile,
            intents: [wrongAttemptIntent]
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let unknown = try ProvisioningReceipt(
            operation: fixture.operation,
            scope: fixture.scope,
            outcome: .unknown,
            certainty: .unknown,
            recovery: .retainLastGoodAndReconcile,
            intents: [fixture.effectIntent()]
        )
        XCTAssertTrue(unknown.requiresReconciliation)
        XCTAssertThrowsError(try ProvisioningReceipt(
            operation: fixture.operation,
            scope: fixture.scope,
            outcome: .confirmed,
            certainty: .unknown,
            recovery: .none
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testPartialUnknownAndCancelledResultsCannotBecomeAuthorizedSuccess() throws {
        let fixture = ProvisioningFixture()
        let request = try fixture.request()
        let plan = try fixture.plan(for: request)
        let unknownReceipt = try ProvisioningReceipt(
            operation: fixture.operation,
            scope: fixture.scope,
            outcome: .unknown,
            certainty: .unknown,
            recovery: .retainLastGoodAndReconcile,
            intents: [fixture.effectIntent()]
        )
        let unknownSet = try fixture.profileSet(for: plan.authorization, receipt: unknownReceipt)
        let validation = try ProfileValidation.evaluate(unknownSet, against: plan.authorization, at: fixture.wallNow)
        XCTAssertEqual(validation.outcome, .reconciliationRequired)
        XCTAssertFalse(validation.isAuthorized)
        XCTAssertTrue(unknownSet.requiresReconciliation)

        let partialReceipt = try ProvisioningReceipt(
            operation: fixture.operation,
            scope: fixture.scope,
            outcome: .partial,
            certainty: .partial,
            recovery: .reconcileBeforeRetry,
            intents: [fixture.effectIntent()]
        )
        let partialSet = try fixture.profileSet(for: plan.authorization, receipt: partialReceipt)
        XCTAssertEqual(try ProfileValidation.evaluate(partialSet, against: plan.authorization, at: fixture.wallNow).outcome, .reconciliationRequired)

        XCTAssertThrowsError(try ProvisioningReceipt(
            operation: fixture.operation,
            scope: fixture.scope,
            outcome: .cancelled,
            certainty: .unknown,
            recovery: .retainLastGoodAndReconcile
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testProfileOverridesAreExactAndCannotFillOtherTargets() throws {
        let fixture = ProvisioningFixture()
        let profile = fixture.profile(for: fixture.mainTarget)
        let override = ProfileOverrideReference(
            accountTeam: fixture.accountTeam,
            targetPath: fixture.mainTarget.path,
            profileID: profile.profileID
        )
        let request = try fixture.request(profileOverrides: [override])
        let auth = BundleAuthorizationPlan(request: request, planRevision: fixture.profilePlanDigest(3))
        XCTAssertNoThrow(try ProvisionPlan(authorization: auth, profileSources: [
            ProfilePlanEntry(targetPath: fixture.mainTarget.path, source: .exactOverride(profile.profileID))
        ]))
        XCTAssertThrowsError(try ProvisionPlan(authorization: auth, profileSources: [
            ProfilePlanEntry(targetPath: fixture.mainTarget.path, source: .exactOverride(fixture.profileID(88)))
        ])) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testRenewalFreezesExistingSignerAndEffectiveBundleIdentifiers() throws {
        let fixture = ProvisioningFixture()
        let binding = try fixture.installedBinding()
        let renewal = try fixture.renewalPlan(binding: binding)
        XCTAssertEqual(renewal.binding.identity, fixture.identity)
        XCTAssertEqual(renewal.authorization.identity, binding.identity)
        XCTAssertEqual(renewal.authorization.targets.first?.effectiveBundleID, binding.target.effectiveBundleID)

        let changedTarget = try fixture.target(
            path: "Payload/Demo.app",
            original: "com.example.demo",
            effective: "com.byStore.changed"
        )
        let changedRequest = try fixture.request(targets: [changedTarget])
        let changedAuthorization = BundleAuthorizationPlan(request: changedRequest, planRevision: fixture.profilePlanDigest(8))
        XCTAssertThrowsError(try ProfileRenewalPlan(
            binding: binding,
            operation: fixture.operation,
            authorization: changedAuthorization
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testProfileInputAndDiagnosticsNeverExposeBytesPathsOrSecrets() throws {
        let fixture = ProvisioningFixture()
        let input = try fixture.profileInput()
        let candidate = try ProfileCandidate(
            input: input,
            target: fixture.mainTarget,
            profile: fixture.profile(for: fixture.mainTarget),
            at: fixture.now
        )
        let sensitivePath = "/private/var/mobile/ProvisioningProfiles/profile.mobileprovision"
        XCTAssertFalse(input.description.contains(input.referenceID.uuidString))
        XCTAssertFalse(input.debugDescription.contains(sensitivePath))
        XCTAssertFalse(candidate.description.contains(input.expectedDigest.digest.hex))
        XCTAssertFalse(candidate.debugDescription.contains(sensitivePath))
        XCTAssertNil(Mirror(reflecting: input).children.first { $0.label == "bytes" })
        XCTAssertNil(Mirror(reflecting: candidate).children.first { $0.label == "cmsBytes" })
        XCTAssertThrowsError(try input.validate(
            target: fixture.mainTarget,
            operation: fixture.operation,
            at: MonotonicInstant(uptimeNanoseconds: 800)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        let otherOperation = OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: AttemptID(rawValue: ProvisioningFixture.uuid(89))
        )
        XCTAssertThrowsError(try input.validate(target: fixture.mainTarget, operation: otherOperation, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }
}

private struct ProvisioningFake: ProvisioningPort {
    let fixture: ProvisioningFixture
    let planValue: ProvisionPlan
    let profileSet: ProfileSet
    let renewalValue: ProfileRenewalPlan
    let candidateValue: ProfileCandidate

    init(
        fixture: ProvisioningFixture,
        plan: ProvisionPlan,
        profileSet: ProfileSet,
        renewal: ProfileRenewalPlan,
        candidate: ProfileCandidate
    ) {
        self.fixture = fixture
        self.planValue = plan
        self.profileSet = profileSet
        self.renewalValue = renewal
        self.candidateValue = candidate
    }

    func plan(_ request: ProvisionRequest, session: SessionLease) async throws -> ProvisionPlan {
        try request.validate(session: session, at: fixture.now, wallClockNow: fixture.wallNow)
        return planValue
    }

    func acquire(_ plan: ProvisionPlan, session: SessionLease) async throws -> ProfileSet {
        try session.validate(scope: plan.authorization.scope, purpose: .provisioning, at: fixture.now)
        return profileSet
    }

    func validate(_ profiles: ProfileSet, against plan: BundleAuthorizationPlan) async throws -> ProfileValidation {
        try ProfileValidation.evaluate(profiles, against: plan, at: fixture.wallNow)
    }

    func renew(_ binding: InstalledProfileBinding, session: SessionLease) async throws -> ProfileRenewalPlan {
        try session.validate(scope: binding.scope, purpose: .provisioning, at: fixture.now)
        return renewalValue
    }

    func importCandidate(_ input: ProfileInput, target: BundleTarget) async throws -> ProfileCandidate {
        try input.validate(target: target, operation: input.operation, at: fixture.now)
        return candidateValue
    }

    func assign(_ candidate: ProfileCandidate, to target: BundleTarget) async throws {
        try candidate.validateForAssignment(to: target, scope: fixture.scope, at: fixture.wallNow)
    }
}

private struct ProvisioningFixture: Sendable {
    static func uuid(_ value: UInt64) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012llX", value))!
    }

    static func digest(_ value: UInt8) -> SHA256Digest {
        let component = String(format: "%02x", value)
        return try! SHA256Digest(hex: String(repeating: component, count: 32))
    }

    static func accountID(_ value: UInt64) -> AccountID { AccountID(rawValue: uuid(value)) }

    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = Self.accountID(2)
    let teamID = AppleTeamID(rawValue: "TEAM123456")
    let accountGeneration = AccountGeneration(rawValue: 3)
    let sessionGeneration = SessionGeneration(rawValue: 4)
    let teamGeneration = TeamGeneration(rawValue: 5)
    let operation = OperationIdentity(
        operationID: OperationID(rawValue: Self.uuid(7)),
        attemptID: AttemptID(rawValue: Self.uuid(8))
    )
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 800))
    let wallNow = Date(timeIntervalSince1970: 1_800_000_000)
    let expectedDevice = try! PortalDeviceIdentifier(rawValue: "synthetic-device-001")
    let identityID = IdentityID(rawValue: Self.uuid(9))

    var generations: ContextGenerations {
        ContextGenerations(
            account: accountGeneration,
            session: sessionGeneration,
            team: teamGeneration
        )
    }

    var keyGenerations: ContextGenerations {
        ContextGenerations(account: accountGeneration, team: teamGeneration)
    }

    var accountTeam: AccountTeamKey { AccountTeamKey(accountID: accountID, appleTeamID: teamID) }

    var scope: AccountTeamScope {
        try! AccountTeamScope(
            installationID: installationID,
            accountID: accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            teamID: teamID,
            teamGeneration: teamGeneration
        )
    }

    var certificateID: CertificateID { CertificateID(digest: Self.digest(10)) }
    var publicKeyFingerprint: PublicKeyFingerprint { PublicKeyFingerprint(digest: Self.digest(11)) }
    var profilePlanRevision: ProfilePlanDigest { ProfilePlanDigest(digest: Self.digest(12)) }
    var expectedDeviceKey: PortalResourceKey {
        try! PortalResourceKey(accountTeam: accountTeam, kind: .device, resourceID: "synthetic-device-001")
    }
    var expectedProfileRevision: PortalResourceRevision { try! PortalResourceRevision(rawValue: "profile-rev-1") }

    var identityPolicy: IdentityPolicy {
        try! IdentityPolicy(
            use: .appleService,
            requiresTrustedIssuer: false,
            requiresPositiveRevocationEvidence: false,
            maximumRevocationEvidenceAgeSeconds: nil
        )
    }

    var signingKey: SigningIdentityKey {
        SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: Self.uuid(13)),
            publicKeyFingerprint: publicKeyFingerprint,
            accountTeam: accountTeam
        )
    }

    var identity: IdentitySelection { try! identitySelection() }

    func identitySelection(team: AppleTeamID? = nil) throws -> IdentitySelection {
        let key = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: Self.uuid(13)),
            publicKeyFingerprint: publicKeyFingerprint,
            accountTeam: AccountTeamKey(accountID: accountID, appleTeamID: team ?? teamID)
        )
        return try IdentitySelection(
            identityID: identityID,
            signingKey: key,
            keyOwner: .team(AccountTeamKey(accountID: accountID, appleTeamID: team ?? teamID)),
            keyGenerations: keyGenerations,
            policy: identityPolicy
        )
    }

    var identityReport: IdentityReport {
        get throws {
            let validity = try CertificateValidity(
                notBefore: wallNow.addingTimeInterval(-100),
                notAfter: wallNow.addingTimeInterval(10_000)
            )
            let revocation = try CertificateRevocationEvidence(
                status: .good,
                evidenceLevel: .serviceAcknowledged,
                observedAt: wallNow.addingTimeInterval(-5)
            )
            let certificate = try CertificateMetadata(
                certificateID: certificateID,
                publicKeyFingerprint: publicKeyFingerprint,
                subject: try CertificateDistinguishedName(rawValue: "CN=Synthetic Provisioning Test"),
                issuer: try CertificateDistinguishedName(rawValue: "CN=Synthetic Apple Development"),
                teamClaim: accountTeam,
                remoteCertificateID: AppleResourceID(rawValue: "cert-synthetic"),
                validity: validity,
                issuerTrust: .trusted,
                revocation: revocation
            )
            return try IdentityReport(
                identityID: identityID,
                signingKey: signingKey,
                keyOwner: .team(accountTeam),
                scope: scope.scope,
                generations: keyGenerations,
                revision: IdentityRevision(rawValue: 1),
                lifecycleStatus: .active,
                keyAvailability: .available,
                keyCorrespondence: .verified,
                certificate: certificate,
                profileMembership: IdentityProfileMembership(status: .none, profileIDs: []),
                observedAt: wallNow.addingTimeInterval(-5)
            )
        }
    }

    var entitlementSet: ProvisioningEntitlements {
        try! ProvisioningEntitlements(entries: [
            ProvisioningEntitlement(
                key: "application-identifier",
                value: .string("TEAM123456.com.example.demo")
            ),
            ProvisioningEntitlement(key: "get-task-allow", value: .boolean(true))
        ])
    }

    var appGroup: ProvisioningGroupAuthorization {
        try! ProvisioningGroupAuthorization(
            accountTeam: accountTeam,
            identifier: try! PortalGroupIdentifier(rawValue: "group.com.example.shared")
        )
    }
    var capability: PortalCapabilityIdentifier { try! PortalCapabilityIdentifier(rawValue: "com.apple.developer.push-notifications") }

    var mainTarget: BundleTarget {
        try! target(path: "Payload/Demo.app", original: "com.example.demo", effective: "com.byStore.demo")
    }

    var extensionTarget: BundleTarget {
        try! BundleTarget(
            path: BundleRelativePath(rawValue: "Payload/Demo.app/PlugIns/Widget.appex"),
            kind: .appExtension,
            parentPath: BundleRelativePath(rawValue: "Payload/Demo.app"),
            originalBundleID: OriginalBundleID(rawValue: "com.example.demo.widget"),
            effectiveBundleID: EffectiveBundleID(rawValue: "com.byStore.demo.widget"),
            capabilities: [PortalCapabilitySetting(identifier: capability, enabled: true)],
            appGroups: [appGroup],
            entitlements: entitlementSet
        )
    }

    var foreignExtensionTarget: BundleTarget {
        try! BundleTarget(
            path: BundleRelativePath(rawValue: "Payload/Demo.app/PlugIns/Foreign.appex"),
            kind: .appExtension,
            parentPath: BundleRelativePath(rawValue: "Payload/Demo.app"),
            originalBundleID: OriginalBundleID(rawValue: "com.other.foreign"),
            effectiveBundleID: EffectiveBundleID(rawValue: "com.other.foreign"),
            entitlements: entitlementSet
        )
    }

    func target(
        path: String,
        original: String,
        effective: String,
        groups: [ProvisioningGroupAuthorization]? = nil
    ) throws -> BundleTarget {
        try BundleTarget(
            path: BundleRelativePath(rawValue: path),
            kind: .application,
            originalBundleID: OriginalBundleID(rawValue: original),
            effectiveBundleID: EffectiveBundleID(rawValue: effective),
            capabilities: [PortalCapabilitySetting(identifier: capability, enabled: true)],
            appGroups: groups ?? [appGroup],
            entitlements: entitlementSet
        )
    }

    func teamScope(account: AccountID) throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: installationID,
            accountID: account,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            teamID: teamID,
            teamGeneration: teamGeneration
        )
    }

    func deviceSnapshot(scope: AccountTeamScope? = nil, status: PortalDeviceStatus = .enabled) throws -> PortalSnapshot {
        let owner = scope ?? self.scope
        let key = try PortalResourceKey(
            accountTeam: AccountTeamKey(accountID: owner.accountID, appleTeamID: owner.teamID!),
            kind: .device,
            resourceID: "synthetic-device-001"
        )
        let descriptor = try PortalDeviceDescriptor(
            key: key,
            identifier: expectedDevice,
            displayName: PortalDisplayName(rawValue: "Synthetic iPhone"),
            status: status,
            version: .server(PortalResourceRevision(rawValue: "device-rev-1"))
        )
        return try PortalSnapshot(
            scope: owner,
            kind: .device,
            revision: PortalSnapshotRevision(rawValue: 1),
            page: PortalPageRequest(limit: 10),
            resources: [.device(descriptor)],
            fetchedAt: wallNow
        )
    }

    func context(operationID: OperationID? = nil, teamGeneration: UInt64? = nil) throws -> FrozenContext {
        let contextGenerations = ContextGenerations(
            account: accountGeneration,
            session: sessionGeneration,
            team: teamGeneration.map(TeamGeneration.init(rawValue:)) ?? self.teamGeneration
        )
        return try FrozenContext(
            operationID: operationID ?? operation.operationID,
            scope: scope.scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: contextGenerations,
            deadline: OperationDeadline(instant: wallNow.addingTimeInterval(120)),
            interactionPolicy: .foreground
        )
    }

    func request(
        targets: [BundleTarget]? = nil,
        profileOverrides: [ProfileOverrideReference] = [],
        portalSnapshots: [PortalSnapshot]? = nil,
        identity: IdentitySelection? = nil,
        context: FrozenContext? = nil
    ) throws -> ProvisionRequest {
        try ProvisionRequest(
            scope: scope,
            expectedDevice: expectedDevice,
            identity: identity ?? self.identity,
            identityReport: identityReport,
            targetGraph: targets ?? [mainTarget],
            profileOverrides: profileOverrides,
            portalSnapshots: portalSnapshots ?? [deviceSnapshot()],
            operation: operation,
            context: context ?? self.context(),
            deadline: deadline
        )
    }

    func session(purpose: ApplePurpose = .provisioning, deadline: MonotonicDeadline? = nil) -> SessionLease {
        let credentialScope = try! Scope(installationID: installationID, accountID: accountID)
        let credential = SecretRef(
            id: Self.uuid(14),
            owner: .accounts,
            purpose: .accountCredential,
            scope: credentialScope,
            generations: ContextGenerations(account: accountGeneration, session: sessionGeneration),
            protectionClass: .accountCredential
        )
        let reference = SessionReference(
            sessionID: SessionID(rawValue: Self.uuid(15)),
            accountID: accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            providerPolicy: try! ProviderPolicyReference(
                providerID: ProviderID(rawValue: "synthetic"),
                revision: ProviderConfigurationRevision(rawValue: 1)
            )
        )
        return try! SessionLease(
            leaseID: Self.uuid(16),
            reference: reference,
            scope: scope,
            purpose: purpose,
            credentialReference: credential,
            deadline: deadline ?? self.deadline,
            issuedAt: now
        )
    }

    func profilePlanDigest(_ value: UInt8) -> ProfilePlanDigest {
        ProfilePlanDigest(digest: Self.digest(value))
    }

    func plan(for request: ProvisionRequest) throws -> ProvisionPlan {
        let authorization = BundleAuthorizationPlan(request: request, planRevision: profilePlanRevision)
        return try ProvisionPlan(
            authorization: authorization,
            profileSources: request.targetGraph.map { ProfilePlanEntry(targetPath: $0.path, source: .acquireNew) }
        )
    }

    func profileID(_ value: UInt8) -> ProfileID { ProfileID(digest: Self.digest(value)) }

    func profile(
        for target: BundleTarget,
        accountTeam: AccountTeamKey? = nil,
        expiresAt: Date? = nil,
        devices: [PortalDeviceIdentifier]? = nil,
        certificateIDs: [CertificateID]? = nil,
        bundlePattern: ProfileBundlePattern? = nil,
        groups: [ProvisioningGroupAuthorization]? = nil,
        capabilities: [PortalCapabilityIdentifier]? = nil,
        entitlements: ProvisioningEntitlements? = nil,
        trust: ProfileSignatureTrust = .cryptographicallyVerified,
        id: UInt8 = 21
    ) -> ProvisioningProfile {
        let resolvedID = profileID(id)
        let evidence = trust == .cryptographicallyVerified
            ? try! ProfileTrustEvidence(profileID: resolvedID, evidenceLevel: .cryptographicallyVerified, verifiedAt: wallNow)
            : nil
        return try! ProvisioningProfile(
            profileID: resolvedID,
            profileUUID: Self.uuid(UInt64(id)),
            accountTeam: accountTeam ?? self.accountTeam,
            bundlePattern: bundlePattern ?? .exact(target.effectiveBundleID),
            createdAt: wallNow.addingTimeInterval(-30),
            expiresAt: expiresAt ?? wallNow.addingTimeInterval(10_000),
            certificateIDs: certificateIDs ?? [certificateID],
            deviceIdentifiers: devices ?? [expectedDevice],
            appGroups: groups ?? target.appGroups,
            capabilities: capabilities ?? target.capabilities.filter(\.enabled).map(\.identifier),
            entitlements: entitlements ?? target.entitlements,
            signatureTrust: trust,
            trustEvidence: evidence,
            externalRevision: expectedProfileRevision
        )
    }

    func receipt(
        outcome: ProvisioningEffectOutcome = .noEffect,
        certainty: EffectCertainty = .unavailable,
        recovery: ProvisioningRecoveryDisposition = .none
    ) throws -> ProvisioningReceipt {
        try ProvisioningReceipt(operation: operation, scope: scope, outcome: outcome, certainty: certainty, recovery: recovery)
    }

    func profileSet(
        for authorization: BundleAuthorizationPlan,
        targets: [BundleTarget]? = nil,
        assignments: [BundleProfileAssignment]? = nil,
        receipt: ProvisioningReceipt? = nil
    ) throws -> ProfileSet {
        let resolvedTargets = targets ?? authorization.targets
        let resolvedAssignments = assignments ?? resolvedTargets.map {
            BundleProfileAssignment(targetPath: $0.path, profile: profile(for: $0, id: $0.kind == .application ? 21 : 22))
        }
        return try ProfileSet(
            scope: authorization.scope,
            operation: authorization.operation,
            planRevision: authorization.planRevision,
            revision: 1,
            assignments: resolvedAssignments,
            receipt: receipt ?? self.receipt()
        )
    }

    func installedBinding() throws -> InstalledProfileBinding {
        try InstalledProfileBinding(
            scope: scope,
            application: InstalledApplicationKey(deviceID: DeviceID(rawValue: Self.uuid(23)), effectiveBundleID: mainTarget.effectiveBundleID),
            device: expectedDevice,
            target: mainTarget,
            profileID: profile(for: mainTarget).profileID,
            profileUUID: profile(for: mainTarget).profileUUID,
            identity: identity,
            certificateID: certificateID,
            revision: ProfileAssignmentRevision(rawValue: 1)
        )
    }

    func renewalPlan(binding: InstalledProfileBinding) throws -> ProfileRenewalPlan {
        let request = try self.request()
        let authorization = BundleAuthorizationPlan(request: request, planRevision: profilePlanDigest(24))
        return try ProfileRenewalPlan(binding: binding, operation: operation, authorization: authorization)
    }

    func profileInput() throws -> ProfileInput {
        try ProfileInput(
            referenceID: Self.uuid(25),
            expectedDigest: profile(for: mainTarget).profileID,
            scope: scope,
            operation: operation,
            deadline: deadline
        )
    }

    func effectIntent(operation: OperationIdentity? = nil) -> OperationEffectIntent {
        let resolvedOperation = operation ?? self.operation
        let planVersion = OperationPlanVersion(revision: 1, digest: Self.digest(26))
        let subject: EvidenceSubjectID = .profile(profile(for: mainTarget).profileID)
        return OperationEffectIntent(
            operationID: resolvedOperation.operationID,
            effectID: EffectID(rawValue: Self.uuid(27)),
            attemptID: resolvedOperation.attemptID,
            planVersion: planVersion,
            kind: .profileMutation,
            scope: scope.scope,
            generations: scope.generations,
            subjectIDs: [subject],
            desiredDigest: Self.digest(28),
            deadline: deadline,
            requiresObservation: true
        )
    }

    func effectReceipt(intent: OperationEffectIntent, certainty: EffectCertainty) -> EffectReceipt {
        EffectReceipt(
            operationID: intent.operationID,
            effectID: intent.effectID,
            scope: intent.scope,
            generations: intent.generations,
            subjectIDs: intent.subjectIDs,
            recordedAt: wallNow,
            certainty: certainty,
            evidence: RedactedEvidence(level: .serviceAcknowledged, expectedDigest: intent.desiredDigest)
        )
    }

    func effectObservation(intent: OperationEffectIntent) -> Observation {
        Observation(
            id: ObservationID(rawValue: Self.uuid(29)),
            operationID: intent.operationID,
            effectID: intent.effectID,
            scope: intent.scope,
            generations: intent.generations,
            subjectIDs: intent.subjectIDs,
            observedAt: wallNow,
            evidence: RedactedEvidence(
                level: .independentlyObserved,
                expectedDigest: intent.desiredDigest,
                actualDigest: intent.desiredDigest
            )
        )
    }
}

private func requireSendable<T: Sendable>(_: T.Type) {}

private func isCodable<T>(_: T.Type) -> Bool { T.self is any Codable.Type }
