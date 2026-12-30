import ByStoreDomain
import Foundation
import XCTest

final class T04ContractAcceptanceTests: XCTestCase {
    func testExactProfileAndEachIndependentCompatibilityFailure() throws {
        let fixture = try ProfileAcceptanceFixture()
        let cases: [(ProfileAcceptanceFixture.Variant, [ProfileValidationIssue])] = [
            (.valid, []),
            (.wrongDevice, [.wrongDevice]),
            (.wrongCertificate, [.wrongCertificate]),
            (.expired, [.expired]),
            (.missingEntitlement, [.missingEntitlement]),
            (.unverifiedCMS, [.untrustedCMS]),
            (.rejectedCMS, [.rejectedCMS, .untrustedCMS])
        ]
        for (index, row) in cases.enumerated() {
            let profile = try fixture.profile(row.0, digestByte: UInt8(index + 1))
            let profiles = try fixture.profiles(profile)
            let result = try ProfileValidation.evaluate(profiles, against: fixture.plan, at: fixture.wall)
            let target = try XCTUnwrap(result.targets.first)
            XCTAssertEqual(result.targets.count, 1)
            XCTAssertEqual(target.targetPath, fixture.target.path)
            XCTAssertEqual(target.profileID, profile.profileID)
            XCTAssertEqual(Set(target.issues), Set(row.1), "\(row.0)")
            XCTAssertEqual(result.outcome, row.1.isEmpty ? .authorized : .incompatible, "\(row.0)")
            XCTAssertEqual(result.planRevision, fixture.plan.planRevision)
            XCTAssertEqual(result.profileSetRevision, profiles.revision)
            XCTAssertFalse(profiles.isCompleteEffect)
        }
    }

    func testWrongTeamAndStalePlanKeepTheLastGoodProfile() throws {
        let fixture = try ProfileAcceptanceFixture()
        let good = try fixture.profile(.valid, digestByte: 1)
        let retained = try fixture.profiles(good)
        let crossTeam = try fixture.profile(.wrongTeam, digestByte: 2)
        XCTAssertThrowsError(try fixture.profiles(crossTeam)) {
            fixture.assertRefused($0, code: .staleGeneration)
        }
        let olderPlan = ProfilePlanDigest(digest: try ProfileAcceptanceFixture.digest(3))
        let older = try fixture.profiles(good, planRevision: olderPlan)
        XCTAssertThrowsError(try ProfileValidation.evaluate(older, against: fixture.plan, at: fixture.wall)) {
            fixture.assertRefused($0, code: .staleGeneration)
        }
        XCTAssertEqual(retained.profile(for: fixture.target.path), good)
        XCTAssertTrue(try ProfileValidation.evaluate(retained, against: fixture.plan, at: fixture.wall).isAuthorized)
    }

    func testCancelledValidationDeliversNoCompatibilityResult() async throws {
        let fixture = try ProfileAcceptanceFixture()
        let retained = try fixture.profiles(fixture.profile(.valid, digestByte: 1))
        let validation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ProfileValidation.evaluate(retained, against: fixture.plan, at: fixture.wall)
        }
        do {
            _ = try await validation.value
            XCTFail("Cancelled validation returned a result.")
        } catch {
            fixture.assertRefused(error, code: .cancelled)
        }
    }
}

private struct ProfileAcceptanceFixture: Sendable {
    enum Variant {
        case valid, wrongDevice, wrongCertificate, wrongTeam, expired, missingEntitlement, unverifiedCMS, rejectedCMS
    }

    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let ids = DeterministicTestIdentifiers(namespace: 0x54)
    let target: BundleTarget
    let plan: BundleAuthorizationPlan
    let team: AccountTeamKey
    let privateDevice = "PRIVATE-T04-DEVICE"
    let privateTeam = "T04SECRET1"

    init() throws {
        let teamID = try AppleTeamID(privateTeam)
        let scope = try AccountTeamScope(
            installationID: ids.installation(), accountID: ids.account(), accountGeneration: .init(rawValue: 1),
            sessionGeneration: .init(rawValue: 1), teamID: teamID, teamGeneration: .init(rawValue: 1)
        )
        team = AccountTeamKey(accountID: scope.accountID, appleTeamID: teamID)
        let bundleID = try EffectiveBundleID("example.t04.private")
        target = try BundleTarget(path: .init(rawValue: "Payload/T04Private.app"), kind: .application,
            originalBundleID: .init(bundleID.rawValue), effectiveBundleID: bundleID,
            entitlements: .init(entries: [.init(key: "private-t04-entitlement", value: .boolean(true))]))
        let fingerprint = try Self.digest(0xa4)
        let signingKey = SigningIdentityKey(certificateID: .init(digest: fingerprint), keyID: .init(ids.request().rawValue),
            publicKeyFingerprint: .init(digest: fingerprint), accountTeam: team)
        let generations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        let identity = try IdentitySelection(identityID: .init(ids.decision().rawValue), signingKey: signingKey,
            keyOwner: .team(team), keyGenerations: generations,
            policy: .init(use: .appleService, requiresTrustedIssuer: true,
                          requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let certificate = try CertificateMetadata(certificateID: signingKey.certificateID,
            publicKeyFingerprint: signingKey.publicKeyFingerprint, subject: nil, issuer: nil, teamClaim: team,
            remoteCertificateID: nil, validity: .init(notBefore: wall.addingTimeInterval(-60), notAfter: wall.addingTimeInterval(600)),
            issuerTrust: .trusted, revocation: .init(status: .good, evidenceLevel: .independentlyObserved, observedAt: wall))
        let report = try IdentityReport(identityID: identity.identityID, signingKey: signingKey, keyOwner: identity.keyOwner,
            scope: scope.scope, generations: generations, revision: .init(rawValue: 1), lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: .init(status: .none, profileIDs: []), observedAt: wall)
        let device = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "T04-DEVICE-KEY"),
            identifier: .init(rawValue: privateDevice), displayName: .init(rawValue: "T04 Fixture"),
            status: .enabled, version: .unversioned)
        let snapshot = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1), page: .init(),
            resources: [.device(device)], fetchedAt: wall)
        let operation = OperationIdentity(operationID: ids.operation(), attemptID: ids.attempt())
        let context = try FrozenContext(operationID: operation.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 0), generations: scope.generations,
            deadline: .init(instant: wall.addingTimeInterval(60)), interactionPolicy: .foreground,
            planDigests: .init(profile: .init(digest: fingerprint)))
        let request = try ProvisionRequest(scope: scope, expectedDevice: device.identifier, identity: identity,
            identityReport: report, targetGraph: [target], portalSnapshots: [snapshot], operation: operation, context: context,
            deadline: .init(instant: .init(uptimeNanoseconds: 20_000_000_000)))
        plan = BundleAuthorizationPlan(request: request, planRevision: .init(digest: fingerprint))
    }

    func profile(_ variant: Variant, digestByte: UInt8) throws -> ProvisioningProfile {
        let id = ProfileID(digest: try Self.digest(digestByte))
        let trust: ProfileSignatureTrust
        switch variant {
        case .unverifiedCMS: trust = .unverified
        case .rejectedCMS: trust = .rejected
        default: trust = .cryptographicallyVerified
        }
        let evidence = try trust == .cryptographicallyVerified
            ? ProfileTrustEvidence(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: wall) : nil
        let owner = try variant == .wrongTeam
            ? AccountTeamKey(accountID: team.accountID, appleTeamID: .init("T04OTHER01")) : team
        let certificate = try variant == .wrongCertificate
            ? CertificateID(digest: Self.digest(0x71)) : plan.identity.signingKey.certificateID
        return try ProvisioningProfile(profileID: id, profileUUID: ids.observation(UInt32(digestByte)).rawValue,
            accountTeam: owner, bundlePattern: .exact(target.effectiveBundleID), createdAt: wall.addingTimeInterval(-60),
            expiresAt: variant == .expired ? wall : wall.addingTimeInterval(100), certificateIDs: [certificate],
            deviceIdentifiers: variant == .wrongDevice ? [] : [plan.expectedDevice], appGroups: [], capabilities: [],
            entitlements: variant == .missingEntitlement ? .init(entries: []) : target.entitlements,
            signatureTrust: trust, trustEvidence: evidence)
    }

    func profiles(_ profile: ProvisioningProfile, planRevision: ProfilePlanDigest? = nil) throws -> ProfileSet {
        let receipt = try ProvisioningReceipt(operation: plan.operation, scope: plan.scope, outcome: .noEffect,
            certainty: .unavailable, recovery: .none)
        return try ProfileSet(scope: plan.scope, operation: plan.operation, planRevision: planRevision ?? plan.planRevision,
            revision: 1, assignments: [.init(targetPath: target.path, profile: profile)], receipt: receipt)
    }

    func assertRefused(_ error: Error, code: FailureCode, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        XCTAssertEqual((error as? Failure)?.operationID, plan.operation.operationID, file: file, line: line)
        for message in [String(describing: error), String(reflecting: error)] {
            XCTAssertFalse(message.contains(privateDevice), file: file, line: line)
            XCTAssertFalse(message.contains(privateTeam), file: file, line: line)
        }
    }

    static func digest(_ byte: UInt8) throws -> ByStoreDomain.SHA256Digest {
        try .init(bytes: Data(repeating: byte, count: 32))
    }
}
