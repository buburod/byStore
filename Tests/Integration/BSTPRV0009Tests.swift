import ByStoreDomain
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTPRV0009Tests: XCTestCase {
    func testBundleChoicesPreserveExplicitEmptyAndSelectOnlyTheirOwnOverrides() async throws {
        let f = try EntitlementsFixture()
        let audio = try f.values([("inter-app-audio", .boolean(true))])
        let saved = try f.override(f.extensionTarget, audio)
        let empty = try f.override(f.main, f.values([]))
        let frozen = try await f.freeze(saved: [saved], confirmed: [empty])
        let reversed = try await f.freeze(saved: [saved], confirmed: [empty], targets: [f.extensionTarget, f.main])
        XCTAssertEqual(frozen, reversed)
        XCTAssertEqual(frozen.targets.map(\.path), [f.main.path, f.extensionTarget.path])
        XCTAssertTrue(frozen.targets[0].entitlements.entries.isEmpty)
        XCTAssertEqual(frozen.targets[1].entitlements, audio)
        XCTAssertEqual(frozen.applicationRevision.rawValue, 2)
        XCTAssertEqual(frozen.context.configurationRevision.rawValue, 5)
        XCTAssertTrue(frozen.targets[1].capabilities.contains(where: {
            $0.identifier.rawValue == "IAD53UNK2F" && $0.enabled
        }))
    }

    func testDisabledEditorUsesSourceChoiceAndIgnoresSavedOverride() async throws {
        let f = try EntitlementsFixture()
        let saved = try f.override(f.main, f.values([]))
        let frozen = try await f.freeze(enabled: false, saved: [saved])
        XCTAssertEqual(frozen.targets[0].entitlements.value(for: "inter-app-audio"), .boolean(true))
        XCTAssertNil(frozen.targets[0].entitlements.value(for: "application-identifier"))
        await f.expect(.invalidInput) { _ = try await f.freeze(enabled: false, confirmed: [saved]) }
    }

    func testDuplicateOrWrongBundleEditorValuesAreRefused() async throws {
        let f = try EntitlementsFixture()
        let empty = try f.override(f.main, f.values([]))
        let wrong = try M07EntitlementOverride(bundleIdentifier: .init("example.private.wrong"),
                                               requestedEntitlements: f.values([]))
        await f.expect(.invalidInput) { _ = try await f.freeze(confirmed: [empty, empty]) }
        await f.expect(.staleGeneration) { _ = try await f.freeze(confirmed: [wrong]) }
        await f.expect(.invalidInput) { _ = try await f.freeze(targets: [f.main, f.main]) }
        await f.expect(.invalidInput) { _ = try await f.freeze(targets: [f.extensionTarget]) }
        let foreign = EffectiveBundleID("example.private.wrong")
        await f.expect(.staleGeneration) { _ = try await f.freeze(applicationID: foreign) }
    }

    func testOnlyIssuedValuesAreDeliveredForEachExactSigningTarget() async throws {
        let f = try EntitlementsFixture()
        let edit = try f.override(f.extensionTarget, f.values([("inter-app-audio", .boolean(true))]))
        let frozen = try await f.freeze(confirmed: [edit])
        let authorization = try f.plan(frozen.targets)
        let profiles = try f.profiles(authorization)
        let value = try f.project(frozen, authorization, profiles)
        XCTAssertEqual(value.operation, f.operation)
        XCTAssertEqual(value.profileRevision, 7)
        XCTAssertEqual(value.profilePlan, authorization.planRevision)
        XCTAssertEqual(value.targets.map(\.binding.profileID), profiles.assignments.map(\.profile.profileID))
        for target in value.targets {
            let issued = try XCTUnwrap(profiles.profile(for: target.target.path))
            XCTAssertEqual(target.entitlements.value(for: "application-identifier"),
                           issued.entitlements.value(for: "application-identifier"))
            XCTAssertEqual(target.entitlements.value(for: "get-task-allow"), .boolean(false))
            XCTAssertEqual(target.entitlements.value(for: "inter-app-audio"), .boolean(true))
            XCTAssertNil(target.entitlements.value(for: "example.private.unrequested"))
            XCTAssertFalse(String(reflecting: target).contains(f.main.effectiveBundleID.rawValue))
        }
        XCTAssertFalse(String(reflecting: frozen).contains(f.main.effectiveBundleID.rawValue))
        XCTAssertFalse(String(reflecting: value).contains(f.main.effectiveBundleID.rawValue))
    }

    func testProfileDigestCanBeBoundAfterFreezingEditorChoices() async throws {
        let f = try EntitlementsFixture()
        let frozen = try await f.freeze(bindProfileDigest: false)
        XCTAssertNil(frozen.context.planDigests.profile)
        let plan = try f.plan(frozen.targets)
        let profiles = try f.profiles(plan)
        let grants = try f.project(frozen, plan, profiles)
        XCTAssertEqual(grants.context.planDigests.profile, plan.planRevision)
        XCTAssertEqual(grants.context.scope, frozen.context.scope)
        XCTAssertEqual(grants.context.generations, frozen.context.generations)
        XCTAssertEqual(grants.context.configurationRevision, frozen.context.configurationRevision)
    }

    func testUnsupportedUserEntitlementAndMismatchedProfileValueAreRefused() async throws {
        let f = try EntitlementsFixture()
        let edit = try f.override(f.main, f.values([("example.private.unrequested-by-profile", .boolean(true))]))
        let frozen = try await f.freeze(confirmed: [edit])
        let authorization = try f.plan(frozen.targets)
        let unsupported = try f.profiles(authorization, adjust: { target, values in
            target == f.main.path ? values.filter { $0.key != "example.private.unrequested-by-profile" } : values
        })
        await f.expect(.userRejected) { _ = try f.project(frozen, authorization, unsupported) }

        let regular = try await f.freeze()
        let plan = try f.plan(regular.targets)
        let wrong = try f.profiles(plan, adjust: { target, values in
            guard target == f.main.path else { return values }
            return try values.map {
                $0.key == "inter-app-audio" ? try .init(key: $0.key, value: .boolean(false)) : $0
            }
        })
        await f.expect(.userRejected) { _ = try f.project(regular, plan, wrong) }
    }

    func testCompleteTargetMapAndFrozenPlanMustMatch() async throws {
        let f = try EntitlementsFixture()
        let frozen = try await f.freeze()
        let authorization = try f.plan(frozen.targets)
        let profiles = try f.profiles(authorization)
        let incomplete = try ProfileSet(scope: profiles.scope, operation: profiles.operation,
            planRevision: profiles.planRevision, revision: profiles.revision,
            assignments: Array(profiles.assignments.prefix(1)), receipt: profiles.receipt)
        await f.expect(.userRejected) { _ = try f.project(frozen, authorization, incomplete) }
        let edited = try await f.freeze(confirmed: [f.override(f.main, f.values([]))])
        await f.expect(.staleGeneration) { _ = try f.project(edited, authorization, profiles) }
        let otherPlan = BundleAuthorizationPlan(request: try f.request(frozen.targets), planRevision: .init(digest: f.otherDigest))
        await f.expect(.staleGeneration) { _ = try f.project(frozen, otherPlan, profiles) }
    }

    func testPartialUnknownAndUnconfirmedProfilesCannotPublishGrants() async throws {
        let f = try EntitlementsFixture()
        let frozen = try await f.freeze()
        let authorization = try f.plan(frozen.targets)
        for (outcome, certainty, code) in [(ProvisioningEffectOutcome.partial, EffectCertainty.partial, FailureCode.partialEffect),
                                            (.unknown, .unknown, .unknownOutcome),
                                            (.recoveryRequired, .partial, .partialEffect),
                                            (.cancelled, .cancelled, .cancelled),
                                            (.noEffect, .unavailable, .unavailable)] {
            let profiles = try f.profiles(authorization, outcome: outcome, certainty: certainty)
            await f.expect(code) { _ = try f.project(frozen, authorization, profiles) }
        }
    }

    func testCancellationAndExpiredPlanRefuseSigningProjection() async throws {
        let f = try EntitlementsFixture()
        let frozen = try await f.freeze()
        let authorization = try f.plan(frozen.targets)
        let profiles = try f.profiles(authorization)
        await f.expect(.deadlineExceeded) {
            _ = try f.project(frozen, authorization, profiles, now: .init(uptimeNanoseconds: 20_000_000_000))
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try f.project(frozen, authorization, profiles)
                return nil as FailureCode?
            } catch {
                return (error as? Failure)?.code
            }
        }
        let code = await cancelled.value
        XCTAssertEqual(code, .cancelled)
    }
}

private struct EntitlementsFixture: Sendable {
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let main: BundleTarget
    let extensionTarget: BundleTarget
    let context: FrozenContext
    let operation: OperationIdentity
    let scope: AccountTeamScope
    let team: AccountTeamKey
    let digest: ByStoreDomain.SHA256Digest
    let otherDigest: ByStoreDomain.SHA256Digest
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))
    let device: PortalDeviceDescriptor
    let selection: IdentitySelection
    let report: IdentityReport

    init() throws {
        scope = try AccountTeamScope(installationID: .init(UUID()), accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            teamID: .init("FIXTUREM07"), teamGeneration: .init(rawValue: 1))
        team = AccountTeamKey(accountID: scope.accountID, appleTeamID: try XCTUnwrap(scope.teamID))
        digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x7f, count: 32))
        otherDigest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x14, count: 32))
        operation = .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        context = try FrozenContext(operationID: operation.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 5), generations: scope.generations,
            deadline: .init(instant: Self.wall.addingTimeInterval(60)), interactionPolicy: .foreground,
            planDigests: .init(profile: .init(digest: digest)))
        let path = try BundleRelativePath(rawValue: "Payload/Private.app")
        main = try .init(path: path, kind: .application, originalBundleID: .init("example.private.application"),
            effectiveBundleID: .init("example.private.application"), entitlements: .init(entries: [
                .init(key: "inter-app-audio", value: .boolean(true)),
                .init(key: "application-identifier", value: .string("OLDTEAM.example.private.application")),
                .init(key: "get-task-allow", value: .boolean(true))
            ]))
        extensionTarget = try .init(path: .init(rawValue: path.rawValue + "/PlugIns/Private.appex"),
            kind: .appExtension, parentPath: path, originalBundleID: .init("example.private.application.extension"),
            effectiveBundleID: .init("example.private.application.extension"), entitlements: .init(entries: []))
        device = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "DEVICE-KEY"),
            identifier: .init(rawValue: "PRIVATE-PROFILE-DEVICE"), displayName: .init(rawValue: "Fixture"),
            status: .enabled, version: .unversioned)
        let key = SigningIdentityKey(certificateID: .init(digest: digest), keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: digest), accountTeam: team)
        let generations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        selection = try IdentitySelection(identityID: .init(UUID()), signingKey: key, keyOwner: .team(team),
            keyGenerations: generations, policy: .init(use: .appleService, requiresTrustedIssuer: true,
                requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let certificate = try CertificateMetadata(certificateID: key.certificateID, publicKeyFingerprint: key.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: nil,
            validity: .init(notBefore: Self.wall.addingTimeInterval(-30), notAfter: Self.wall.addingTimeInterval(600)),
            issuerTrust: .trusted, revocation: .init(status: .good, evidenceLevel: .independentlyObserved, observedAt: Self.wall))
        report = try IdentityReport(identityID: selection.identityID, signingKey: key, keyOwner: selection.keyOwner,
            scope: scope.scope, generations: generations, revision: .init(rawValue: 1), lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: .init(status: .none, profileIDs: []), observedAt: Self.wall)
    }

    func values(_ entries: [(String, ProvisioningEntitlementValue)]) throws -> ProvisioningEntitlements {
        try .init(entries: entries.map { try .init(key: $0.0, value: $0.1) })
    }

    func override(_ target: BundleTarget, _ values: ProvisioningEntitlements) throws -> M07EntitlementOverride {
        try .init(bundleIdentifier: target.effectiveBundleID, requestedEntitlements: values)
    }

    func freeze(enabled: Bool = true, saved: [M07EntitlementOverride] = [], confirmed: [M07EntitlementOverride] = [],
                targets: [BundleTarget]? = nil, applicationID: EffectiveBundleID? = nil,
                bindProfileDigest: Bool = true) async throws -> EntitlementsCustomization.Frozen {
        let context = bindProfileDigest ? self.context : try FrozenContext(operationID: self.context.operationID,
            scope: scope.scope, configurationRevision: self.context.configurationRevision, generations: scope.generations,
            deadline: self.context.deadline, interactionPolicy: self.context.interactionPolicy)
        let globalScope = try SettingScope(installationID: scope.installationID)
        let setting = try ConfigurationSetting(identity: .init(id: SettingID(M07Settings.set041), scope: globalScope),
            value: .init(boolean: enabled), businessOwner: .provisioning)
        let config = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: 1, revision: context.configurationRevision),
            scope: globalScope, settings: [setting])
        let global = try await M07Settings.loadGlobalConfiguration(from: EntitlementsFixtureConfiguration(value: config),
            expectedScope: globalScope, expectedRevision: context.configurationRevision)
        let source = SourceID(UUID())
        let original = applicationID.map { OriginalBundleID($0.rawValue) } ?? main.originalBundleID
        let appScope = try SettingScope(identity: Scope(installationID: scope.installationID, accountID: team.accountID,
            teamID: team.appleTeamID, appID: .catalog(.init(sourceID: source, originalBundleID: original)), sourceID: source))
        let frozen = try M07FrozenProvisioningConfiguration(global: global,
            application: .init(scope: appScope, revision: .init(rawValue: 2), entitlementOverrides: saved),
            session: .init(context: context), context: context, expectedApplicationScope: appScope)
        let membership = try TeamMembershipSnapshot(reference: .init(membershipID: .init(UUID()), accountTeam: team, revision: .init(rawValue: 1)),
            displayName: "Private membership", kind: .individual, program: .free, fetchedAt: Self.wall)
        return try EntitlementsCustomization.freeze(targets ?? [main, extensionTarget], configuration: frozen,
            membership: membership, confirmed: confirmed, additionalEntitlements: values([]))
    }

    func request(_ targets: [BundleTarget]) throws -> ProvisionRequest {
        let snapshot = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1), page: .init(),
            resources: [.device(device)], fetchedAt: Self.wall)
        return try ProvisionRequest(scope: scope, expectedDevice: device.identifier, identity: selection,
            identityReport: report, targetGraph: targets, portalSnapshots: [snapshot],
            operation: operation, context: context, deadline: deadline)
    }

    func plan(_ targets: [BundleTarget]) throws -> BundleAuthorizationPlan {
        try .init(request: request(targets), planRevision: .init(digest: digest))
    }

    func profiles(_ plan: BundleAuthorizationPlan, outcome: ProvisioningEffectOutcome = .confirmed,
                  certainty: EffectCertainty = .confirmed,
                  adjust: (BundleRelativePath, [ProvisioningEntitlement]) throws -> [ProvisioningEntitlement] = { _, entries in entries })
        throws -> ProfileSet {
        let assignments = try plan.targets.enumerated().map { index, target in
            let id = ProfileID(digest: index == 0 ? digest : otherDigest)
            let entries = try target.entitlements.entries + [
                .init(key: "application-identifier", value: .string("FIXTUREM07." + target.effectiveBundleID.rawValue)),
                .init(key: "get-task-allow", value: .boolean(false)),
                .init(key: "example.private.unrequested", value: .boolean(true))
            ]
            let profile = try ProvisioningProfile(profileID: id, profileUUID: UUID(), accountTeam: team,
                bundlePattern: .exact(target.effectiveBundleID), createdAt: Self.wall.addingTimeInterval(-20),
                expiresAt: Self.wall.addingTimeInterval(500), certificateIDs: [selection.signingKey.certificateID],
                deviceIdentifiers: [device.identifier], appGroups: [], capabilities: target.capabilities.filter(\.enabled).map(\.identifier),
                entitlements: .init(entries: adjust(target.path, entries)), signatureTrust: .cryptographicallyVerified,
                trustEvidence: .init(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: Self.wall))
            return BundleProfileAssignment(targetPath: target.path, profile: profile)
        }
        let subjects = assignments.map { EvidenceSubjectID.profile($0.profile.profileID) }
        let id = EffectID(UUID())
        let intent = EffectIntent(operationID: operation.operationID, effectID: id, attemptID: operation.attemptID,
            planVersion: .init(revision: 1, digest: digest), kind: .profileMutation, scope: scope.scope, generations: scope.generations,
            subjectIDs: subjects, desiredDigest: digest, deadline: deadline, requiresObservation: true)
        let evidence = RedactedEvidence(level: .independentlyObserved, expectedDigest: digest, actualDigest: digest)
        let done = EffectReceipt(operationID: operation.operationID, effectID: id, scope: scope.scope, generations: scope.generations,
            subjectIDs: subjects, recordedAt: Self.wall, certainty: .confirmed, evidence: evidence)
        let observation = Observation(id: .init(UUID()), operationID: operation.operationID, effectID: id,
            scope: scope.scope, generations: scope.generations, subjectIDs: subjects, observedAt: Self.wall, evidence: evidence)
        let receipt = try ProvisioningReceipt(operation: operation, scope: scope, outcome: outcome, certainty: certainty,
            recovery: certainty == .unknown || certainty == .partial ? .retainLastGoodAndReconcile : .none,
            intents: outcome == .noEffect || outcome == .cancelled ? [] : [intent],
            effects: outcome == .confirmed ? [done] : [], observations: outcome == .confirmed ? [observation] : [])
        return try ProfileSet(scope: scope, operation: operation, planRevision: plan.planRevision, revision: 7,
                              assignments: assignments, receipt: receipt)
    }

    func project(_ frozen: EntitlementsCustomization.Frozen, _ plan: BundleAuthorizationPlan, _ profiles: ProfileSet,
                 now: MonotonicInstant = .init(uptimeNanoseconds: 10)) throws -> EntitlementsCustomization.SigningGrants {
        try EntitlementsCustomization.project(frozen, plan: plan, profiles: profiles, at: now, wallTime: Self.wall)
    }

    func expect(_ code: FailureCode, _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed refusal", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            for output in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(output.contains(main.effectiveBundleID.rawValue), file: file, line: line)
                XCTAssertFalse(output.contains(device.identifier.rawValue), file: file, line: line)
            }
        }
    }
}

private struct EntitlementsFixtureConfiguration: ConfigurationPort {
    let value: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.featureUnsupported) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
}
