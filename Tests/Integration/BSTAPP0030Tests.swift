import ByStoreDomain
import Foundation
import XCTest
#if !SWIFT_PACKAGE
@testable import ByStore
#endif

final class BSTAPP0030Tests: XCTestCase {
    func testManifestPreservesAllExactLogicalAndUnsignedRoles() throws {
        let identity = try Self.identity()
        XCTAssertEqual(identity.schemaVersion, 1)
        XCTAssertEqual(identity.logical.application, "io.github.buburod.bystore")
        XCTAssertEqual(identity.logical.widget, "io.github.buburod.bystore.widgets")
        XCTAssertEqual(identity.logical.helper, "io.github.buburod.bystore.helper")
        XCTAssertEqual(identity.launchURL.name, "io.github.buburod.bystore.install")
        XCTAssertEqual(identity.launchURL.scheme, "bystore")
        XCTAssertEqual(identity.groups.widgets, "group.io.github.buburod.bystore.widgets")
        XCTAssertEqual(identity.groups.transfer, "group.io.github.buburod.bystore.transfer")
        XCTAssertEqual(identity.privateVaultServiceSuffix, ".private-vault.v1")
        for role in ProductIdentity.Role.allCases {
            let suffix = role == .application ? "" : "." + (role == .widget ? "widgets" : "helper")
            XCTAssertEqual(identity.unsignedFixture[role], "com.example.bystore.local" + suffix)
        }
        #if !SWIFT_PACKAGE
        let declared = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
        XCTAssertEqual(declared.count, 1)
        XCTAssertEqual(declared.first?["CFBundleURLSchemes"] as? [String], [identity.launchURL.scheme])
        XCTAssertEqual(declared.first?["CFBundleURLName"] as? String, identity.unsignedFixture.application + ".install")
        #endif
    }

    func testIndependentInstallsKeepPrivateVaultAndNeverGuessGrants() throws {
        let fixture = try Fixture(identity: Self.identity())
        let result = try fixture.match()
        XCTAssertEqual(result.privateContainer, fixture.appID)
        XCTAssertEqual(result.privateVaultService, fixture.appID.rawValue + ".private-vault.v1")
        XCTAssertEqual(result.privateVaultAccessGroup, fixture.prefix + "." + fixture.appID.rawValue)
        XCTAssertNil(result.widgetGroup)
        XCTAssertNil(result.transferGroup)
        XCTAssertEqual(result, try fixture.match())
    }

    func testExtendedGrantsRemainSeparateAndReplacementRetainsTargetIdentity() throws {
        let fixture = try Fixture(identity: Self.identity(), widgets: true, transfer: true)
        let result = try fixture.match()
        XCTAssertEqual(result.widgetGroup, fixture.mapping.widgetGroup?.identifier)
        XCTAssertEqual(result.transferGroup, fixture.mapping.transferGroup?.identifier)
        XCTAssertNotEqual(result.widgetGroup, result.transferGroup)
        XCTAssertEqual(fixture.targets[.helper]?.effectiveBundleID, EffectiveBundleID("test.private.replacement"))
        XCTAssertEqual(fixture.targets[.helper]?.originalBundleID, OriginalBundleID(fixture.identity.logical.helper))
        XCTAssertEqual(result.privateContainer, fixture.appID)
        XCTAssertFalse(String(reflecting: result).contains(fixture.appID.rawValue))
        XCTAssertFalse(String(reflecting: fixture.mapping).contains(fixture.prefix))
        XCTAssertFalse(String(reflecting: try fixture.observations[.application]).contains(fixture.prefix))
    }

    func testMissingOptionalGrantsDisableOnlyTheirOwnCapability() throws {
        let identity = try Self.identity()
        let widgetsOnly = try Fixture(identity: identity, widgets: true).match()
        let transferOnly = try Fixture(identity: identity, transfer: true).match()
        XCTAssertNotNil(widgetsOnly.widgetGroup)
        XCTAssertNil(widgetsOnly.transferGroup)
        XCTAssertNotNil(transferOnly.transferGroup)
        XCTAssertNil(transferOnly.widgetGroup)
        XCTAssertEqual(widgetsOnly.privateContainer, transferOnly.privateContainer)
    }

    func testWrongSignedIdentityPrefixAndReplacementFailBeforeDelivery() throws {
        let fixture = try Fixture(identity: Self.identity(), transfer: true)
        let wrongID = try fixture.observation(.widget, bundleID: .init("test.private.unrelated"))
        try expect(.integrityFailure, fixture: fixture) { try fixture.match(replacing: [.widget: wrongID]) }
        let wrongPrefix = try fixture.observation(.application, appIdentifier: "WRONGSEED1." + fixture.appID.rawValue)
        try expect(.integrityFailure, fixture: fixture) { try fixture.match(replacing: [.application: wrongPrefix]) }
        let collision = try fixture.observation(.helper, bundleID: fixture.appID)
        try expect(.integrityFailure, fixture: fixture) { try fixture.match(replacing: [.helper: collision]) }
        let sameID = try fixture.observation(.widget, bundleID: fixture.appID)
        try expect(.integrityFailure, fixture: fixture) { try fixture.match(replacing: [.widget: sameID]) }
    }

    func testHistoricalOrWrongTeamProfileCannotAuthorizeAnyTarget() throws {
        let fixture = try Fixture(identity: Self.identity(), widgets: true, transfer: true)
        for role in ProductIdentity.Role.allCases {
            let wrongProfile = try fixture.observation(role, profileID: .init(digest: digest(31)))
            try expect(.staleGeneration, fixture: fixture) { try fixture.match(replacing: [role: wrongProfile]) }
            let untrusted = try fixture.observation(role, verified: false)
            try expect(.staleGeneration, fixture: fixture) { try fixture.match(replacing: [role: untrusted]) }
        }
        let wrongTeam = try fixture.observation(.application, signedTeam: AppleTeamID("OTHERTEAM1"))
        try expect(.staleGeneration, fixture: fixture) { try fixture.match(replacing: [.application: wrongTeam]) }
        let staleSet = try fixture.validation(profileSetRevision: 4)
        try expect(.staleGeneration, fixture: fixture) { try fixture.match(validation: staleSet) }
        let wrongPlan = try fixture.validation(planRevision: .init(digest: digest(30)))
        try expect(.staleGeneration, fixture: fixture) { try fixture.match(validation: wrongPlan) }
        let reconciled = try fixture.validation(issue: .unknownOutcome)
        try expect(.staleGeneration, fixture: fixture) { try fixture.match(validation: reconciled) }
        try expect(.staleGeneration, fixture: fixture) { try fixture.match(at: fixture.now.addingTimeInterval(60)) }
    }

    func testRejectsCrossMembershipSharedKeychainAndUnissuedGrants() throws {
        let fixture = try Fixture(identity: Self.identity(), widgets: true, transfer: true)
        let widget = try XCTUnwrap(fixture.mapping.widgetGroup)
        let transfer = try XCTUnwrap(fixture.mapping.transferGroup)
        let helperCrossGrant = try fixture.observation(.helper, groups: [widget.identifier, transfer.identifier])
        try expect(.userRejected, fixture: fixture) { try fixture.match(replacing: [.helper: helperCrossGrant]) }
        let widgetCrossGrant = try fixture.observation(.widget, groups: [transfer.identifier])
        try expect(.userRejected, fixture: fixture) { try fixture.match(replacing: [.widget: widgetCrossGrant]) }
        let unissued = try fixture.observation(.widget, profileGroups: [])
        try expect(.userRejected, fixture: fixture) { try fixture.match(replacing: [.widget: unissued]) }
        let sharedVault = try fixture.observation(.widget, keychain: [fixture.prefix + "." + fixture.appID.rawValue])
        try expect(.integrityFailure, fixture: fixture) { try fixture.match(replacing: [.widget: sharedVault]) }
        let independent = try Fixture(identity: fixture.identity)
        let inserted = try independent.observation(.application, groups: [widget.identifier])
        try expect(.userRejected, fixture: independent) { try independent.match(replacing: [.application: inserted]) }
    }

    func testReservedTransferGroupInReplacementProfileRequiresManagerApproval() throws {
        let fixture = try Fixture(identity: Self.identity(), transfer: true, approveManagerTransfer: false)
        XCTAssertNil(fixture.mapping.transferGroup)
        try expect(.userRejected, fixture: fixture) { try fixture.match() }
    }

    func testInvalidManifestFailsClosedAndDoesNotDisclosePayload() throws {
        let fixture = try Fixture(identity: Self.identity())
        let sentinel = "PRIVATE-UNTRUSTED-NAMESPACE"
        let raw = try Self.manifestBytes()
        var parsed = try XCTUnwrap(PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any])
        parsed["schemaVersion"] = 2
        let future = try PropertyListSerialization.data(fromPropertyList: parsed, format: .binary, options: 0)
        for malformed in [Data(), Data(sentinel.utf8), Data(repeating: 0, count: 16_385), future] {
            try expect(.invalidInput, fixture: fixture) { try ProductIdentity.decode(malformed) }
        }
        parsed["schemaVersion"] = 1
        parsed["groups"] = ["widgets": sentinel, "transfer": sentinel]
        let wrongRoles = try PropertyListSerialization.data(fromPropertyList: parsed, format: .binary, options: 0)
        XCTAssertThrowsError(try ProductIdentity.decode(wrongRoles)) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
            XCTAssertFalse(String(reflecting: $0).contains(sentinel))
        }
        XCTAssertEqual(try fixture.match().privateContainer, fixture.appID)
    }

    func testCancelledAdmissionHasNoNamespaceToPublish() async throws {
        let fixture = try Fixture(identity: Self.identity())
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try fixture.match()
                return nil as FailureCode?
            } catch {
                return (error as? Failure)?.classification.code
            }
        }.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(try fixture.match().privateContainer, fixture.appID)
    }

    private static func identity() throws -> ProductIdentity {
        #if SWIFT_PACKAGE
        try ProductIdentity.decode(manifestBytes())
        #else
        try ProductIdentity.bundled()
        #endif
    }

    private static func manifestBytes() throws -> Data {
        #if SWIFT_PACKAGE
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["BYSTORE_PRODUCT_IDENTITY_FIXTURE"])
        return try Data(contentsOf: URL(fileURLWithPath: path))
        #else
        let url = try XCTUnwrap(Bundle.main.url(forResource: "ProductIdentity", withExtension: "plist"))
        return try Data(contentsOf: url)
        #endif
    }

    private func expect<T>(_ code: FailureCode, fixture: Fixture, _ action: () throws -> T) throws {
        XCTAssertThrowsError(try action()) {
            let failure = $0 as? Failure
            XCTAssertEqual(failure?.classification.code, code)
            XCTAssertFalse(String(describing: $0).contains(fixture.appID.rawValue))
            XCTAssertFalse(String(reflecting: $0).contains(fixture.team.appleTeamID.rawValue))
            XCTAssertFalse(String(reflecting: $0).contains(fixture.prefix))
        }
    }
}

private func digest(_ value: UInt8) throws -> SHA256Digest {
    try SHA256Digest(bytes: Data(repeating: value, count: 32))
}

private struct Fixture: Sendable {
    typealias Role = ProductIdentity.Role

    let identity: ProductIdentity
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let team = AccountTeamKey(accountID: AccountID(UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, 48))),
                              appleTeamID: AppleTeamID("FIXTURE777"))
    let prefix = "PRIVATE123"
    let appID = EffectiveBundleID("test.private.byStore")
    let targets: [Role: BundleTarget]
    let mapping: ProductIdentity.ApprovedMapping

    init(
        identity: ProductIdentity, widgets: Bool = false, transfer: Bool = false, approveManagerTransfer: Bool = true
    ) throws {
        self.identity = identity
        let appPath = try BundleRelativePath(rawValue: "Payload/ByStore.app")
        let widget = try widgets ? ProvisioningGroupAuthorization(
            accountTeam: team, identifier: PortalGroupIdentifier(rawValue: identity.groups.widgets)) : nil
        let transferGroup = try transfer ? ProvisioningGroupAuthorization(
            accountTeam: team, identifier: PortalGroupIdentifier(rawValue: identity.groups.transfer)) : nil
        let managerTransfer = approveManagerTransfer ? transferGroup : nil
        let helperID = transfer ? EffectiveBundleID("test.private.replacement") : nil
        let entitlements = try ProvisioningEntitlements(entries: [])
        var targets: [Role: BundleTarget] = [
            .application: try BundleTarget(path: appPath, kind: .application,
                originalBundleID: .init(identity.logical.application), effectiveBundleID: appID,
                appGroups: [widget, managerTransfer].compactMap { $0 }, entitlements: entitlements),
            .widget: try BundleTarget(path: .init(rawValue: "Payload/ByStore.app/PlugIns/ByStoreWidgets.appex"),
                kind: .appExtension, parentPath: appPath, originalBundleID: .init(identity.logical.widget),
                effectiveBundleID: .init(appID.rawValue + ".widgets"), appGroups: [widget].compactMap { $0 },
                entitlements: entitlements)
        ]
        if let helperID, let transferGroup {
            let targetGrant = try ProvisioningGroupAuthorization(accountTeam: team,
                identifier: PortalGroupIdentifier(rawValue: "group.test.private.replacement"))
            targets[.helper] = try BundleTarget(path: .init(rawValue: "Payload/Replacement.app"), kind: .application,
                originalBundleID: .init(identity.logical.helper), effectiveBundleID: helperID,
                appGroups: [transferGroup, targetGrant], entitlements: entitlements)
        }
        self.targets = targets
        mapping = ProductIdentity.ApprovedMapping(team: team, targets: targets, profilePlan: .init(digest: try digest(10)),
            profileSetRevision: 3, applicationIdentifierPrefixes: targets.mapValues { _ in "PRIVATE123" },
            widgetGroup: widget, transferGroup: managerTransfer, replacementTarget: helperID)
    }

    var observations: [Role: ProductIdentity.SignedTarget] {
        get throws {
            try Dictionary(uniqueKeysWithValues: targets.keys.map { ($0, try observation($0)) })
        }
    }

    func observation(
        _ role: Role, bundleID: EffectiveBundleID? = nil, appIdentifier: String? = nil,
        signedTeam: AppleTeamID? = nil, profileID: ProfileID? = nil, verified: Bool = true,
        groups: Set<PortalGroupIdentifier>? = nil, profileGroups: [ProvisioningGroupAuthorization]? = nil,
        keychain: Set<String>? = nil
    ) throws -> ProductIdentity.SignedTarget {
        let target = try XCTUnwrap(targets[role])
        let claimed = bundleID ?? target.effectiveBundleID
        let applicationIdentifier = appIdentifier ?? prefix + "." + claimed.rawValue
        let id = try profileID ?? Self.profileID(role)
        let evidence = try verified ? ProfileTrustEvidence(profileID: id, evidenceLevel: .cryptographicallyVerified,
            verifiedAt: now.addingTimeInterval(-10)) : nil
        let profile = try ProvisioningProfile(profileID: id,
            profileUUID: UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, 49)), accountTeam: team,
            bundlePattern: .exact(target.effectiveBundleID), createdAt: now.addingTimeInterval(-60),
            expiresAt: now.addingTimeInterval(60), certificateIDs: [.init(digest: digest(20))], deviceIdentifiers: [],
            appGroups: profileGroups ?? target.appGroups, capabilities: [], entitlements: target.entitlements,
            signatureTrust: verified ? .cryptographicallyVerified : .unverified, trustEvidence: evidence)
        return .init(bundleID: claimed, team: signedTeam ?? team.appleTeamID, applicationIdentifier: applicationIdentifier,
            keychainAccessGroups: keychain ?? [applicationIdentifier],
            appGroups: groups ?? Set(target.appGroups.map(\.identifier)), profile: profile)
    }

    func validation(
        profileSetRevision: UInt64 = 3, planRevision: ProfilePlanDigest? = nil, issue: ProfileValidationIssue? = nil
    ) throws -> ProfileValidation {
        try ProfileValidation(planRevision: planRevision ?? mapping.profilePlan, profileSetRevision: profileSetRevision,
            evaluatedAt: now, outcome: issue == nil ? .authorized : .reconciliationRequired,
            targets: targets.map { role, target in
                try TargetProfileValidation(targetPath: target.path, profileID: Self.profileID(role),
                    issues: [issue].compactMap { $0 })
            })
    }

    func match(
        replacing: [Role: ProductIdentity.SignedTarget] = [:], validation: ProfileValidation? = nil, at date: Date? = nil
    ) throws -> ProductIdentity.MatchedNamespace {
        try identity.match(observations.merging(replacing) { _, replacement in replacement },
            mapping: mapping, profileValidation: validation ?? self.validation(), at: date ?? now)
    }

    private static func profileID(_ role: Role) throws -> ProfileID {
        let value: UInt8 = switch role {
        case .application: 1
        case .widget: 2
        case .helper: 3
        }
        return try .init(digest: digest(value))
    }
}
