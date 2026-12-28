import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0004Tests: XCTestCase {
    func testDefaultInstallReviewsAllDeclaredEntitlementsAndKeepsPrivacyEvidence() async throws {
        let f = try PermissionFixture(command: .install)
        let observation = try f.observed()
        let read = PermissionReadFixture(observation)
        let decision = PermissionDecisionFixture()
        let owner = try f.review(read)
        let outcome = try await owner.evaluate(f.subject, decide: { await decision.approve($0) })
        guard case .reviewed(let result) = outcome else { return XCTFail("Expected review") }
        XCTAssertEqual(result.mode, .all)
        XCTAssertEqual(result.subject, f.subject)
        XCTAssertEqual(result.sourceRevision, f.declarations.release.catalogRevision)
        XCTAssertEqual(result.manifest.id, observation.candidate.metadata.manifest.id)
        XCTAssertEqual(result.delta.all.count, 3)
        XCTAssertEqual(Set(result.delta.all.map(\.kind)), [.entitlement, .privacy])
        XCTAssertEqual(result.delta.reviewable.map(\.identifier.value), [f.sharedPermission, f.addedPermission])
        XCTAssertEqual(result.delta.added, result.delta.all)
        XCTAssertTrue(result.delta.removed.isEmpty)
        let prompts = await decision.prompts
        let request = try XCTUnwrap(prompts.first?.request)
        let approval = try XCTUnwrap(result.approval)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(prompts.first?.manifestID, result.manifest.id)
        XCTAssertEqual(prompts.first?.releaseID, f.declarations.release.id)
        XCTAssertEqual(approval.request, request)
        XCTAssertEqual(approval.answer.choice, .approve)
        XCTAssertEqual(request.attemptID, f.subject.attemptID)
        XCTAssertEqual(request.generations, f.subject.selection.generations)
        let reads = await read.calls
        XCTAssertEqual(reads, 2)
        f.assertRedacted(result, prompts[0], result.delta, observation, observation.candidate)
    }

    func testAddedReviewKeepsTargetsSeparateAndPreservesRemovedPermissions() async throws {
        let f = try PermissionFixture(command: .update)
        let a = try f.observed()
        let b = try f.observed(reverse: true)
        XCTAssertEqual(a, b)
        let reviewA = try f.review(PermissionReadFixture(a))
        let reviewB = try f.review(PermissionReadFixture(b))
        let outA = try await reviewA.evaluate(f.subject)
        let outB = try await reviewB.evaluate(f.subject)
        XCTAssertEqual(outA, outB)
        guard case .deferred(let delta) = outA else { return XCTFail("Expected foreground review") }
        XCTAssertEqual(delta.reviewable.map(\.identifier.value), [f.addedPermission])
        XCTAssertEqual(delta.reviewable.first?.target, f.extensionBundle)
        XCTAssertEqual(delta.removed.map(\.identifier.value), [f.removedPermission])
        XCTAssertTrue(delta.all.contains(where: { $0.target == f.originalBundle && $0.identifier.value == f.sharedPermission }))

        let moved = try f.observed(extensionPermission: f.sharedPermission, mainContainsShared: false)
        let outcome = try await f.review(PermissionReadFixture(moved)).evaluate(f.subject)
        guard case .deferred(let delta) = outcome else { return XCTFail("Expected grant on the new target") }
        XCTAssertEqual(delta.reviewable.map(\.target), [f.extensionBundle])
        XCTAssertEqual(delta.reviewable.map(\.identifier.value), [f.sharedPermission])
    }

    func testUnchangedPermissionsDoNotInterruptAnUpdate() async throws {
        let f = try PermissionFixture(command: .update)
        let observation = try f.observed(extensionPermission: nil)
        let decision = PermissionDecisionFixture()
        let result = try await f.review(PermissionReadFixture(observation)).evaluate(f.subject, decide: { await decision.approve($0) })
        guard case .reviewed(let review) = result else { return XCTFail("Expected a complete comparison") }
        XCTAssertTrue(review.delta.reviewable.isEmpty)
        XCTAssertNil(review.approval)
        let prompts = await decision.prompts
        XCTAssertTrue(prompts.isEmpty)
    }

    func testProfileRenewalResignAndDisabledOptionalCheckingKeepMandatoryVerification() async throws {
        for command in [AppCommand.profileRefresh(trigger: .init(UUID())), .fullResign, .install] {
            let f = try PermissionFixture(command: command)
            let observation = try f.observed()
            let read = PermissionReadFixture(observation)
            let decisions = PermissionDecisionFixture()
            let owner = try f.review(read, disabled: command == .install)
            let result = try await owner.evaluate(f.subject, decide: { await decisions.approve($0) })
            XCTAssertEqual(result, .notRequired)
            let reads = await read.calls
            let prompts = await decisions.prompts
            XCTAssertEqual(reads, 0)
            XCTAssertTrue(prompts.isEmpty)
        }
        let missing = VerificationDimension.mandatoryLocal.subtracting([.entitlements])
        XCTAssertThrowsError(try VerificationPolicy(revision: 1, requiredDimensions: missing))
    }

    func testLegacyCatalogAndLocalImportDoNotMisrepresentDeclarationVerification() async throws {
        let legacy = try PermissionFixture(command: .install, schemaVersion: 1, declaredPermissions: [])
        let legacyInput = try legacy.observed()
        let choice = PermissionDecisionFixture()
        let legacyResult = try await legacy.review(PermissionReadFixture(legacyInput)).evaluate(legacy.subject, decide: { await choice.approve($0) })
        XCTAssertEqual(legacyResult, .notRequired)
        let prompts = await choice.prompts
        XCTAssertTrue(prompts.isEmpty)

        let local = try PermissionFixture(command: .install, local: true)
        let localRead = try PermissionReadFixture(local.observed())
        let localResult = try await local.review(localRead).evaluate(local.subject)
        XCTAssertEqual(localResult, .notRequired)
        let localReads = await localRead.calls
        XCTAssertEqual(localReads, 0)
    }

    func testMissingDeclarationAndUnexpectedContentDigestFailBeforeConsent() async throws {
        let missing = try PermissionFixture(command: .install, declaredPermissions: ["fixture.private.old"])
        let decision = PermissionDecisionFixture()
        let reviewer = try missing.review(PermissionReadFixture(missing.observed()))
        await missing.expect(.integrityFailure) { _ = try await reviewer.evaluate(missing.subject, decide: { await decision.approve($0) }) }
        let mismatched = try PermissionFixture(command: .install)
        let otherBytes = try mismatched.observed(candidateDigest: mismatched.otherDigest)
        let other = try mismatched.review(PermissionReadFixture(otherBytes))
        await mismatched.expect(.integrityFailure) { _ = try await other.evaluate(mismatched.subject, decide: { await decision.approve($0) }) }
        let prompts = await decision.prompts
        XCTAssertTrue(prompts.isEmpty)
    }

    func testCompleteTargetCoverageAndDebugPermissionAreRequired() async throws {
        let f = try PermissionFixture(command: .install)
        XCTAssertThrowsError(try f.observed(omitExtension: true)) { error in
            XCTAssertEqual((error as? Failure)?.code, .integrityFailure)
        }
        let observation = try f.observed(debug: true)
        let owner = try f.review(PermissionReadFixture(observation))
        await f.expect(.integrityFailure) { _ = try await owner.evaluate(f.subject) }
        let ordinary = try f.observed()
        XCTAssertFalse(ordinary.candidate.permissions.contains(where: { $0.identifier.value == "get-task-allow" }))
    }

    func testUpdateRequiresAnExactCurrentInstalledBaseline() async throws {
        let f = try PermissionFixture(command: .update)
        let missing = try f.observed(omitBaseline: true)
        let noBaseline = try f.review(PermissionReadFixture(missing))
        await f.expect(.unavailable) { _ = try await noBaseline.evaluate(f.subject) }
        let stale = try f.observed(priorRevision: 7)
        let staleReview = try f.review(PermissionReadFixture(stale))
        await f.expect(.staleGeneration) { _ = try await staleReview.evaluate(f.subject) }
        let wrongLease = try f.observed(foreignPrevious: true)
        let wrongReview = try f.review(PermissionReadFixture(wrongLease))
        await f.expect(.staleGeneration) { _ = try await wrongReview.evaluate(f.subject) }
    }

    func testCatalogRevisionAndExactDeclarationKindsCannotBeSubstituted() async throws {
        let f = try PermissionFixture(command: .install)
        let other = try PermissionFixture(command: .install, schemaVersion: 1)
        XCTAssertThrowsError(try PermissionReview.Declarations(release: f.declarations.release, source: other.feed)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let namesInPrivacy = try PermissionFixture(command: .install, declaredPermissions: [], privacyContainsEntitlements: true)
        let read = try PermissionReadFixture(namesInPrivacy.observed())
        let review = try namesInPrivacy.review(read)
        await namesInPrivacy.expect(.integrityFailure) { _ = try await review.evaluate(namesInPrivacy.subject) }
    }

    func testHeadlessDeferralAndRejectedOrForeignAnswersHaveNoApproval() async throws {
        let f = try PermissionFixture(command: .install, interaction: .backgroundReadOnly)
        let headless = try f.review(PermissionReadFixture(f.observed()))
        let consent = PermissionDecisionFixture()
        guard case .deferred = try await headless.evaluate(f.subject, decide: { await consent.approve($0) }) else {
            return XCTFail("Expected deferred review")
        }
        let calls = await consent.prompts
        XCTAssertTrue(calls.isEmpty)

        let foreground = try PermissionFixture(command: .install)
        let owner = try foreground.review(PermissionReadFixture(foreground.observed()))
        await foreground.expect(.userRejected) {
            _ = try await owner.evaluate(foreground.subject) { PermissionDecisionFixture.answer($0, choice: .reject) }
        }
        await foreground.expect(.staleGeneration) {
            _ = try await owner.evaluate(foreground.subject) { prompt in
                DecisionAnswer(requestID: prompt.request.id, operationID: prompt.request.operationID, attemptID: .init(UUID()),
                               generations: prompt.request.generations, choice: .approve)
            }
        }
    }

    func testSourceAndArtifactChangesAfterConsentRejectTheFrozenSelection() async throws {
        let f = try PermissionFixture(command: .install)
        let initial = try f.observed()
        let refreshed = try f.observed(corpusTitle: "Changed after preview")
        let replaced = try f.observed(candidateDigest: f.otherDigest)
        for (replacement, expected) in [(refreshed, FailureCode.staleGeneration), (replaced, .integrityFailure)] {
            let read = PermissionReadFixture(initial)
            let review = try f.review(read)
            await f.expect(expected) {
                _ = try await review.evaluate(f.subject) { prompt in
                    await read.replace(replacement)
                    return PermissionDecisionFixture.answer(prompt)
                }
            }
        }
    }

    func testInvalidConfigurationCancellationDeadlineAndReadFailureStayTyped() async throws {
        let f = try PermissionFixture(command: .install)
        let seen = try f.observed()
        let read = PermissionReadFixture(seen)
        let malformed = try f.review(read, malformed: true)
        await f.expect(.invalidInput) { _ = try await malformed.evaluate(f.subject) }
        let fresh = try f.review(read)
        let cancelled = Task {
            try await fresh.evaluate(f.subject) { prompt in
                withUnsafeCurrentTask { $0?.cancel() }
                return PermissionDecisionFixture.answer(prompt)
            }
        }
        await f.expect(.cancelled) { _ = try await cancelled.value }
        let elapsed = PermissionClock(instant: f.subject.selection.deadline.instant)
        let expired = try f.review(read, clock: elapsed)
        await f.expect(.deadlineExceeded) { _ = try await expired.evaluate(f.subject) }
        let failed = try f.review(PermissionReadFixture(seen, shouldFail: true))
        await f.expect(.persistenceFailure) { _ = try await failed.evaluate(f.subject) }
    }

    func testConfigurationChangeDuringInspectionCannotDeliverAnUnpromptedReview() async throws {
        let f = try PermissionFixture(command: .update)
        let ready = try f.observed(extensionPermission: nil)
        let config = try f.configuration()
        let next = try f.snapshot(disabled: true, revision: 2)
        let owner = PermissionReview(configuration: config, clock: f.clock) { _ in
            await config.replace(next)
            return ready
        }
        await f.expect(.staleGeneration) { _ = try await owner.evaluate(f.subject) }
    }

    func testDeclarationsFromAnIdenticalFeedInAnotherInstallationDoNotCarryAuthority() async throws {
        let f = try PermissionFixture(command: .install)
        let matching = try f.observed(corpusTitle: "Permission fixture", foreignCorpusInstallation: true)
        XCTAssertEqual(matching.declarations.release.catalogRevision, f.declarations.release.catalogRevision)
        let owner = try f.review(PermissionReadFixture(matching))
        await f.expect(.staleGeneration) { _ = try await owner.evaluate(f.subject) }
    }

    func testConfigurationChangeDuringConsentNeverReinterpretsAnExistingReview() async throws {
        let f = try PermissionFixture(command: .install)
        let read = try PermissionReadFixture(f.observed())
        let config = try f.configuration()
        let owner = PermissionReview(configuration: config, clock: f.clock, read: { try await read.read($0) })
        let next = try f.snapshot(disabled: true, revision: 2)
        await f.expect(.staleGeneration) {
            _ = try await owner.evaluate(f.subject) { prompt in
                await config.replace(next)
                return PermissionDecisionFixture.answer(prompt)
            }
        }
        let promptReads = await read.calls
        XCTAssertEqual(promptReads, 2)
    }
}

private struct PermissionFixture: Sendable {
    let ids = DeterministicTestIdentifiers(namespace: 197)
    let clock = PermissionClock()
    let sourceID = SourceID(UUID())
    let originalBundle = OriginalBundleID(rawValue: "example.private.permission")
    let extensionBundle = OriginalBundleID(rawValue: "example.private.permission.extension")
    let sharedPermission = "fixture.private.common"
    let addedPermission = "fixture.private.new"
    let removedPermission = "fixture.private.old"
    let digest: SHA256Digest
    let otherDigest: SHA256Digest
    let priorDigest: SHA256Digest
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100))
    let feed: DecodedCatalogSource
    let declarations: PermissionReview.Declarations
    let subject: PermissionReview.Subject
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let slot: InstalledApplicationKey
    let installedID = InstalledAppID(UUID())
    let declaredPermissions: [String]
    let schemaVersion: UInt32

    init(command: AppCommand, schemaVersion: UInt32 = 2,
         declaredPermissions: [String] = ["fixture.private.common", "fixture.private.new"],
         privacyContainsEntitlements: Bool = false, interaction: InteractionPolicy = .foreground, local: Bool = false) throws {
        self.declaredPermissions = declaredPermissions
        self.schemaVersion = schemaVersion
        digest = try SHA256Digest(hex: String(repeating: "a1", count: 32))
        otherDigest = try SHA256Digest(hex: String(repeating: "b2", count: 32))
        priorDigest = try SHA256Digest(hex: String(repeating: "c3", count: 32))
        let sourceKey = SourceApplicationKey(sourceID: sourceID, originalBundleID: originalBundle)
        let installation = ids.installation()
        let generations = ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 1))
        slot = InstalledApplicationKey(deviceID: ids.device(), effectiveBundleID: .init(rawValue: "example.private.slot"))
        let context = CatalogRequestContext(operation: .init(operationID: ids.operation(2), attemptID: ids.attempt(2)),
            scope: try Scope(installationID: installation, sourceID: sourceID), generations: .init(),
            sourceGeneration: .init(rawValue: 1), deadline: deadline)
        let feedInput = SourceInput(url: try XCTUnwrap(URL(string: "https://example.invalid/fixture")), context: context)
        feed = try Self.decode(feedInput, clock: clock, schema: schemaVersion, originalBundle: originalBundle,
            declared: declaredPermissions, digest: digest, title: "Permission fixture", privacyContainsEntitlements: privacyContainsEntitlements)
        let release = try Self.release(feed, source: sourceKey, id: .init(UUID()))
        declarations = try PermissionReview.Declarations(release: release, source: feed)
        let operation = OperationIdentity(operationID: ids.operation(), attemptID: ids.attempt(), requestID: ids.request())
        let isInstalled = command != .install
        let scope = try Scope(installationID: installation, accountID: ids.account(), teamID: .init("PRIVATE-REVIEW-TEAM"),
            deviceID: ids.device(), appID: local ? nil : (isInstalled ? .installed(slot) : .catalog(sourceKey)), sourceID: sourceID)
        let item: ApplicationSelection
        if local {
            item = .imported(artifactID: .init(digest: .init(digest: digest), kind: .init("ipa")), manifestID: nil,
                             originalBundleID: originalBundle)
        } else if isInstalled {
            item = .installed(id: installedID, key: slot, revision: try .init(rawValue: 3))
        } else {
            item = .catalog(key: sourceKey, releaseID: release.id)
        }
        let selection = try SelectionContext(scope: scope, selectedApplications: [item],
            configurationRevision: .init(rawValue: 1), generations: generations, interactionPolicy: interaction, deadline: deadline)
        let frozen = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: selection.configurationRevision, generations: generations,
            deadline: .init(instant: date.addingTimeInterval(60)), interactionPolicy: interaction)
        let plan = try OperationPlan(kind: command.operationKind, context: frozen, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: digest), deadline: deadline)
        let acquisition = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: digest)),
            operation: operation, scope: scope, generations: generations,
            source: local ? .localSelection(UUID()) : .remote(release.artifactURL), expectedDigest: release.contentDigest,
            expectedByteCount: release.expectedByteCount, releaseID: local ? nil : release.id, deadline: deadline)
        subject = try PermissionReview.Subject(command: command, selection: selection, plan: plan,
                                                attemptID: operation.attemptID, acquisition: PermissionReview.Mode(command: command) == .none ? nil : acquisition)
    }

    private static func decode(_ input: SourceInput, clock: PermissionClock, schema: UInt32, originalBundle: OriginalBundleID,
                               declared: [String], digest: SHA256Digest, title: String,
                               privacyContainsEntitlements: Bool = false) throws -> DecodedCatalogSource {
        let entitlements = privacyContainsEntitlements ? [] : declared
        let privacy = ["NSCameraUsageDescription"] + (privacyContainsEntitlements
            ? ["fixture.private.common", "fixture.private.new"] : [])
        let feed: [String: Any] = ["name": title, "version": schema, "apps": [[
            "name": "Fixture", "bundleIdentifier": originalBundle.rawValue, "developerName": "Fixture creator",
            "localizedDescription": "Description", "iconURL": "https://example.invalid/icon.png",
            "versions": [["version": "2.0", "date": "2025-01-03", "downloadURL": "https://example.invalid/private.ipa",
                          "sha256": digest.hex, "size": 20]],
            "appPermissions": ["entitlements": entitlements,
                               "privacy": Dictionary(uniqueKeysWithValues: privacy.map { ($0, "Declared") })]
        ]]]
        return try LegacyAndModernSourceFormats.decode(JSONSerialization.data(withJSONObject: feed, options: [.sortedKeys]),
            input: input, policy: FetchPolicy(context: input.context, expectedRevision: 4), clock: clock)
    }

    private static func release(_ decoded: DecodedCatalogSource, source: SourceApplicationKey, id: ReleaseID) throws
        -> ReleaseDescriptor {
        let app = try XCTUnwrap(decoded.apps.first)
        let item = try XCTUnwrap(app.releases.first)
        let revision = CatalogRevision(sourceID: source.sourceID, revision: decoded.expectedRevision + 1,
            sourceGeneration: decoded.context.sourceGeneration, corpusDigest: decoded.payloadDigest)
        return try ReleaseDescriptor(id: id, sourceAppID: .init(UUID()), sourceApplication: source,
            track: item.track, version: item.version, build: item.build, platform: .init("ios"),
            descriptorDigest: item.descriptorDigest, catalogRevision: revision, artifactURL: item.downloadURL,
            contentDigest: item.contentDigest, expectedByteCount: item.byteCount, operatingSystems: item.operatingSystems,
            feedOrder: 0, publishedAt: item.date)
    }

    func observed(reverse: Bool = false, extensionPermission: String? = "fixture.private.new",
                  mainContainsShared: Bool = true, candidateDigest: SHA256Digest? = nil, debug: Bool = false,
                  omitExtension: Bool = false, omitBaseline: Bool = false, priorRevision: UInt64 = 3,
                  foreignPrevious: Bool = false, corpusTitle: String? = nil,
                  foreignCorpusInstallation: Bool = false) throws -> PermissionReview.Observed {
        let declarations: PermissionReview.Declarations
        if let corpusTitle {
            let url = feed.identity.normalizedURL
            let scope = try foreignCorpusInstallation ? Scope(installationID: ids.installation(2), sourceID: sourceID)
                                                      : feed.context.scope
            let context = CatalogRequestContext(operation: feed.context.operation, scope: scope,
                generations: feed.context.generations, sourceGeneration: feed.context.sourceGeneration, deadline: deadline)
            let input = SourceInput(url: try XCTUnwrap(URL(string: url.rawValue)), context: context)
            let updated = try Self.decode(input, clock: clock, schema: schemaVersion, originalBundle: originalBundle,
                declared: declaredPermissions, digest: digest, title: corpusTitle)
            declarations = try .init(release: Self.release(updated, source: self.declarations.release.key.sourceApplication,
                                                           id: self.declarations.release.id), source: updated)
        } else {
            declarations = self.declarations
        }
        let candidate = try inspect(candidateDigest ?? digest, main: mainContainsShared ? [sharedPermission] : [],
            extra: extensionPermission.map { [$0] } ?? [], reverse: reverse, debug: debug, omitExtension: omitExtension)
        let baseline: PermissionReview.InstalledBaseline?
        if subject.command == .update && !omitBaseline {
            let prior = try inspect(priorDigest, main: [sharedPermission, removedPermission], extra: [], reverse: reverse,
                                    foreign: foreignPrevious)
            let metadata = prior.metadata.manifest
            let installed = try InstalledApplicationRecord(installedApplicationID: installedID, key: slot,
                revision: .init(rawValue: priorRevision), scope: subject.selection.scope, mainBundlePath: .init(rawValue: "Payload/Private.app"),
                originalMainBundleID: originalBundle, extensions: [], artifactID: metadata.artifactID,
                manifestID: metadata.id, profileBindings: [], version: "1.0", installedAt: date,
                activity: .active, evidence: .init(level: .independentlyObserved))
            baseline = try PermissionReview.InstalledBaseline(record: installed, inspection: prior)
        } else { baseline = nil }
        return PermissionReview.Observed(subject: subject, candidate: candidate, declarations: declarations, baseline: baseline)
    }

    func inspect(_ digest: SHA256Digest, main: [String], extra: [String], reverse: Bool, debug: Bool = false,
                 omitExtension: Bool = false, foreign: Bool = false) throws -> PermissionReview.Inspection {
        let artifactID = ArtifactID(digest: .init(digest: digest), kind: .init("ipa"))
        let manifestID = ManifestID(digest: digest)
        let base = try BundleRelativePath(rawValue: "Payload/Private.app")
        let plugin = try BundleRelativePath(rawValue: "Payload/Private.app/PlugIns/Hidden.appex")
        let core = try ManifestTarget(path: base, kind: .mainApplication, originalBundleID: originalBundle,
            executablePath: .init(rawValue: base.rawValue + "/Private"), executableDigest: digest, infoPlistDigest: digest, byteCount: 10)
        let extensionTarget = try ManifestTarget(path: plugin, kind: .appExtension, parentPath: base, originalBundleID: extensionBundle,
            executablePath: .init(rawValue: plugin.rawValue + "/Hidden"), executableDigest: digest, infoPlistDigest: digest, byteCount: 10)
        let manifest = try BundleManifest(id: manifestID, artifactID: artifactID, revision: 1,
            originalMainBundleID: originalBundle, targets: [core, extensionTarget], platform: .init("ios"), expandedByteCount: 20)
        let ref = try ArtifactRef(id: artifactID, byteCount: 20, manifestID: manifestID, storageReferenceID: ids.request(3).rawValue)
        let lease = try ArtifactLease(id: ids.request(digest == priorDigest ? 5 : 4).rawValue, artifact: ref,
            operation: foreign ? .init(operationID: ids.operation(8), attemptID: ids.attempt(8)) : subject.identity,
            scope: subject.selection.scope, generations: subject.selection.generations, deadline: deadline, issuedAt: clock.now())
        let entitlements = try main.map { try ProvisioningEntitlement(key: $0, value: .boolean(true)) } + [
            ProvisioningEntitlement(key: "application-identifier", value: .string("PRIVATE-REVIEW-TEAM.slot")),
            ProvisioningEntitlement(key: "get-task-allow", value: .boolean(debug))
        ]
        let p1 = try PermissionReview.TargetPermissions(path: base, entitlements: .init(entries: entitlements),
                                                       privacyKeys: [CatalogText("NSCameraUsageDescription~ipad")])
        let p2 = try PermissionReview.TargetPermissions(path: plugin, entitlements: .init(entries:
            extra.map { try ProvisioningEntitlement(key: $0, value: .boolean(true)) }), privacyKeys: [])
        let metadata = try BundleMetadata(manifest: manifest, version: .init("2.0"), build: .init("1"))
        return try PermissionReview.Inspection(metadata: metadata, lease: lease,
            targets: omitExtension ? [p1] : (reverse ? [p2, p1] : [p1, p2]))
    }

    func snapshot(disabled: Bool? = nil, revision: UInt64 = 1, malformed: Bool = false) throws -> ConfigSnapshot {
        let scope = try SettingScope(installationID: subject.selection.scope.installationID)
        var settings: [ConfigurationSetting] = []
        if disabled != nil || malformed {
            settings = [try ConfigurationSetting(identity: .init(id: SettingID(M11Settings.permissionCheckingDisabledSettingID),
                scope: scope), value: malformed ? SettingValue(string: "private malformed setting") : SettingValue(boolean: disabled == true),
                businessOwner: .operations)]
        }
        return try ConfigSnapshot(id: .init(scope: scope.identity, schemaVersion: 1, revision: .init(rawValue: revision)),
                                  scope: scope, settings: settings)
    }

    func configuration(disabled: Bool? = nil, malformed: Bool = false) throws -> PermissionConfigFixture {
        try PermissionConfigFixture(value: snapshot(disabled: disabled, malformed: malformed), schema: M11Settings.configurationSchema())
    }

    func review(_ read: PermissionReadFixture, disabled: Bool? = nil, malformed: Bool = false,
                clock: PermissionClock? = nil) throws -> PermissionReview {
        try PermissionReview(configuration: configuration(disabled: disabled, malformed: malformed),
                             clock: clock ?? self.clock, read: { try await read.read($0) })
    }

    func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                _ run: () async throws -> Void) async {
        do {
            try await run()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            assertRedacted(failure)
        } catch {
            XCTFail("Unexpected untyped error \(error)", file: file, line: line)
        }
    }

    func assertRedacted(_ values: Any...) {
        for value in values {
            for sentinel in ["PRIVATE-REVIEW-TEAM", "private malformed setting", "example.private.permission",
                             "private.ipa", "NSCameraUsageDescription", sharedPermission, addedPermission] {
                XCTAssertFalse(String(describing: value).contains(sentinel))
                XCTAssertFalse(String(reflecting: value).contains(sentinel))
            }
        }
    }
}

private struct PermissionClock: MonotonicClock {
    var instant = MonotonicInstant(uptimeNanoseconds: 10)
    func now() -> MonotonicInstant { instant }
}

private actor PermissionReadFixture {
    var observation: PermissionReview.Observed
    let shouldFail: Bool
    private(set) var calls = 0

    init(_ observation: PermissionReview.Observed, shouldFail: Bool = false) {
        self.observation = observation
        self.shouldFail = shouldFail
    }

    func read(_ subject: PermissionReview.Subject) throws -> PermissionReview.Observed {
        calls += 1
        if shouldFail { throw permissionFixtureFailure(.persistenceFailure) }
        return observation
    }

    func replace(_ observation: PermissionReview.Observed) { self.observation = observation }
}

private actor PermissionConfigFixture: ConfigurationPort {
    var value: ConfigSnapshot
    let schema: SettingSchema

    init(value: ConfigSnapshot, schema: SettingSchema) {
        self.value = value
        self.schema = schema
    }

    func replace(_ value: ConfigSnapshot) { self.value = value }

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard value.scope == scope, schema.validateSnapshot(value).isEmpty else {
            throw permissionFixtureFailure(.invalidInput)
        }
        return value
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        throw permissionFixtureFailure(.invariantViolation)
    }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw permissionFixtureFailure(.invariantViolation) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw permissionFixtureFailure(.invariantViolation)
    }
}

private actor PermissionDecisionFixture {
    private(set) var prompts: [PermissionReview.Prompt] = []

    func approve(_ prompt: PermissionReview.Prompt) -> DecisionAnswer {
        prompts.append(prompt)
        return Self.answer(prompt)
    }

    static func answer(_ prompt: PermissionReview.Prompt, choice: DecisionChoice = .approve) -> DecisionAnswer {
        let request = prompt.request
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: choice)
    }
}

private func permissionFixtureFailure(_ code: FailureCode) -> Failure {
    Failure(classification: .init(domain: .persistence, code: code, phase: .acquiring,
                                  retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
}
