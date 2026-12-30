@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTPRV0005Tests: XCTestCase {
    func testMainAndExtensionsUseExactIssuedProfilesAndReopenTheirBindings() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, sources: .new)
        let commands = try await f.commands(request)
        let result = try await f.acquire(store, request, commands: Array(commands.reversed()))
        let prepared = try f.prepared(result)
        XCTAssertEqual(prepared.profiles.assignments.map(\.targetPath), f.targets.map(\.path))
        XCTAssertEqual(prepared.profiles.assignments.map(\.profile.profileID), f.profiles.map(\.profileID))
        XCTAssertEqual(prepared.profiles.receipt.intents.map(\.effectID), commands.map(\.effect.effectID))
        let submitted = f.peer.submissions
        XCTAssertEqual(submitted.count, 3)
        XCTAssertTrue(submitted.allSatisfy { $0.url.path.hasSuffix("/downloadTeamProvisioningProfile.action") })
        for (command, target) in zip(commands, f.targets) {
            let journal = try await store.readPortalMutation(command.effect, schema: f.schema)
            XCTAssertEqual(journal?.status, .confirmed)
            XCTAssertEqual(prepared.file(for: target.path)?.digest, prepared.profiles.profile(for: target.path)?.profileID.digest)
        }
        XCTAssertNil(prepared.file(for: try .init(rawValue: "Payload/Private.app/PlugIns/Absent.appex")))
        try await store.close()
        let reopened = try await f.open()
        let historical = try await f.readDraft(request, revision: prepared.profiles.revision, in: reopened)
        XCTAssertEqual(historical, prepared.profiles)
        for target in f.targets {
            let used = try XCTUnwrap(prepared.profiles.profile(for: target.path))
            let persisted = try await f.owner(reopened).historicalProfile(used.profileID, scope: f.scope, deadline: f.deadline)
            XCTAssertEqual(persisted?.file, prepared.file(for: target.path))
        }
        XCTAssertEqual(f.peer.submissions.map(\.id), submitted.map(\.id))
        try await reopened.close()
    }

    func testExplicitMainReuseChecksEveryTargetAndDeliversOneProtectedFile() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, policy: .useMainProfile, sources: .shared)
        let result = try await f.acquire(store, request)
        let prepared = try f.prepared(result)
        XCTAssertEqual(prepared.profiles.assignments.count, 3)
        XCTAssertEqual(Set(prepared.profiles.assignments.map(\.profile.profileID)), [f.shared.profileID])
        XCTAssertEqual(Set(f.targets.compactMap { prepared.file(for: $0.path) }).count, 1)
        XCTAssertEqual(prepared.profiles.receipt.intents.map(\.kind), [.profileMutation])
        XCTAssertEqual(prepared.profiles.receipt.effects.first?.certainty, .confirmed)
        XCTAssertTrue(f.peer.submissions.isEmpty)
        let signing = try SigningPlan(operation: f.operation, context: request.operation.context,
            originalArtifact: f.artifact, manifest: f.manifest, artifactPlanDigest: .init(digest: f.digest),
            profileSet: prepared.profiles, identitySelection: f.selection, enginePolicyRevision: 1)
        XCTAssertEqual(signing.profileBindings.map(\.targetPath), f.targets.map(\.path))
        let stored = try await f.readDraft(request, revision: prepared.profiles.revision, in: store)
        XCTAssertEqual(stored?.assignments, prepared.profiles.assignments)
        XCTAssertEqual(stored?.receipt.outcome, .noEffect)
        try await store.close()
    }

    func testExplicitReuseCannotFillAnExtensionWithMissingEntitlements() async throws {
        let f = try ProfileWorkflowFixture(extensionEntitlement: true)
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, policy: .useMainProfile, sources: .shared)
        let result = try await f.acquire(store, request)
        guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected incompatible extension") }
        XCTAssertEqual(recovery.failure.code, .userRejected)
        XCTAssertEqual(recovery.protectedFiles.count, 1)
        XCTAssertNil(recovery.commit)
        XCTAssertTrue(recovery.attempted.isEmpty)
        try await f.assertUnchanged(request, in: store)
        try await store.close()
    }

    func testMissingAndMismatchedExtensionNeverUseTheMainProfileByDefault() async throws {
        for missing in [true, false] {
            let f = try ProfileWorkflowFixture()
            defer { f.cleanup() }
            let store = try await f.open()
            let request = try await f.request(store, sources: .retained)
            let result = try await f.acquire(store, request, transform: { material, target in
                guard target == f.targets.last else { return material }
                if missing { return nil }
                let incompatible = try f.profile(for: f.targets[0], id: material.profile.profileID)
                return .init(profile: incompatible, file: material.file)
            })
            guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected an unavailable assignment") }
            XCTAssertEqual(recovery.failure.code, missing ? .unavailable : .userRejected)
            XCTAssertNil(recovery.draft)
            XCTAssertTrue(f.peer.submissions.isEmpty)
            try await f.assertUnchanged(request, in: store)
            try await store.close()
        }
    }

    func testRetainedExtensionRejectsWrongDeviceCertificateExpiryAndTrust() async throws {
        for rejection in ProfileWorkflowFixture.BadProfile.allCases {
            let f = try ProfileWorkflowFixture()
            defer { f.cleanup() }
            let store = try await f.open()
            let request = try await f.request(store, sources: .retained)
            let result = try await f.acquire(store, request, transform: { material, target in
                guard target == f.targets.last else { return material }
                return .init(profile: try f.profile(for: target, id: material.profile.profileID, rejection: rejection),
                             file: material.file)
            })
            guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected typed profile refusal") }
            XCTAssertEqual(recovery.failure.code, .userRejected)
            XCTAssertFalse(String(reflecting: recovery).contains(f.device.identifier.rawValue))
            XCTAssertFalse(String(describing: recovery.failure).contains(f.targets[0].path.rawValue))
            XCTAssertFalse(String(reflecting: recovery.failure).contains(f.scope.teamID!.rawValue))
            try await f.assertUnchanged(request, in: store)
            try await store.close()
        }
    }

    func testForeignReceiptMaterialAndProtectedFileDoNotPublish() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, sources: .new)
        let commands = try await f.commands(request)
        let result = try await f.acquire(store, request, commands: commands, transform: { material, target in
            guard target.kind == .appExtension else { return material }
            // The profile is valid for this bundle, but the M05 receipt names a different CMS.
            return .init(profile: try f.profile(for: target, id: f.shared.profileID), file: material.file)
        })
        guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected digest refusal") }
        XCTAssertEqual(recovery.failure.code, .integrityFailure)
        XCTAssertEqual(recovery.receipts.count, 2)
        XCTAssertEqual(f.peer.submissions.count, 2)
        XCTAssertNil(recovery.commit)
        try await f.assertUnchanged(request, in: store)
        try await store.close()
    }

    func testUnownedFileReferencePreservesLastGoodAssignment() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let initial = try await f.request(store, sources: .retained)
        let accepted = try f.prepared(await f.acquire(store, initial))
        let next = try await f.request(store, sources: .retained)
        let result = try await f.acquire(store, next, transform: { material, target in
            guard target.kind == .appExtension else { return material }
            let file = material.file
            let wrong = try ProtectedFileReference(id: file.id, rootID: file.rootID, owner: .artifacts, operation: file.operation,
                scope: file.scope, generations: file.generations, digest: file.digest, byteCount: file.byteCount, revision: file.revision)
            return .init(profile: material.profile, file: wrong)
        })
        guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected file ownership refusal") }
        XCTAssertEqual(recovery.failure.code, .integrityFailure)
        XCTAssertNil(recovery.commit)
        try await f.assertUnchanged(next, in: store)
        let lastGood = try await f.readDraft(initial, revision: accepted.profiles.revision, in: store)
        XCTAssertEqual(lastGood?.assignments, accepted.profiles.assignments)
        XCTAssertTrue(f.peer.submissions.isEmpty)
        try await store.close()
    }

    func testPortalPartialAndUnknownPreserveEarlierReceiptWithoutPublishing() async throws {
        for state in [EffectCertainty.partial, .unknown] {
            let f = try ProfileWorkflowFixture()
            defer { f.cleanup() }
            f.peer.interrupt(f.targets[1], certainty: state)
            let store = try await f.open()
            let request = try await f.request(store, sources: .new)
            let commands = try await f.commands(request)
            let result = try await f.acquire(store, request, commands: commands)
            guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected Portal recovery") }
            XCTAssertEqual(recovery.attempted.map(\.target), [f.targets[0].path, f.targets[1].path])
            XCTAssertEqual(recovery.receipts.map(\.certainty), [.confirmed, state])
            XCTAssertEqual(recovery.failure.retry, .afterReconciliation)
            XCTAssertEqual(recovery.protectedFiles.map(\.digest), [f.profiles[0].profileID.digest])
            XCTAssertEqual(f.peer.submissions.count, 2)
            try await f.assertUnchanged(request, in: store)
            try await store.close()
            let reopened = try await f.open()
            let record = try await reopened.readPortalMutation(commands[1].effect, schema: f.schema)
            XCTAssertEqual(record?.status, state == .partial ? .partial : .unknown)
            XCTAssertEqual(f.peer.submissions.count, 2)
            try await reopened.close()
        }
    }

    func testStoreUncertaintyUsesExistingWriterReadbackAndKeepsLastGoodOnFailure() async throws {
        for (fault, commits) in [(PrivateStoreFault.unknownBeforeSave, false), (.unknownAfterSave, true)] {
            let f = try ProfileWorkflowFixture()
            defer { f.cleanup() }
            let store = try await f.open(fault: fault)
            let request = try await f.request(store, sources: .retained)
            let result = try await f.acquire(store, request)
            if commits {
                let ready = try f.prepared(result)
                XCTAssertEqual(ready.commit.disposition, .committed)
                XCTAssertEqual(ready.profiles.revision, try request.expectedRevision.successor().value)
            } else {
                guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected unresolved write") }
                XCTAssertEqual(recovery.commit?.certainty, .unknown)
                XCTAssertEqual(recovery.protectedFiles.count, 3)
                XCTAssertEqual(recovery.failure.code, .unknownOutcome)
                try await f.assertUnchanged(request, in: store)
            }
            XCTAssertTrue(f.peer.submissions.isEmpty)
            try await store.close()
        }
    }

    func testMissingDraftReadbackRetainsVerifiedCommitAndNoSecondWrite() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, policy: .removeAll, sources: .retained)
        let result = try await f.acquire(store, request, observeDraft: false)
        guard case .recoveryRequired(let recovery) = result else { return XCTFail("Expected readback recovery") }
        XCTAssertEqual(recovery.commit?.disposition, .committed)
        XCTAssertEqual(recovery.failure.code, .integrityFailure)
        let revision = try await f.revision(store)
        XCTAssertEqual(revision, try request.expectedRevision.successor())
        let draft = try await f.readDraft(request, revision: revision.value, in: store)
        XCTAssertEqual(draft?.assignments.map(\.targetPath), [f.targets[0].path])
        XCTAssertTrue(f.peer.submissions.isEmpty)
        try await store.close()
    }

    func testCancellationDeadlineAndStaleGenerationCannotPublish() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, sources: .retained)
        await f.expect(.deadlineExceeded) { _ = try await f.acquire(store, request, clock: ExpiredProfileClock()) }
        let wrong = try SessionLease(leaseID: UUID(), reference: f.session.reference, scope: f.scope,
            purpose: .portalRead, credentialReference: f.session.credentialReference, deadline: f.deadline,
            issuedAt: f.clock.now())
        await f.expect(.staleGeneration) { _ = try await f.acquire(store, request, session: wrong) }
        let cancelled = Task {
            try await f.acquire(store, request, transform: { material, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return material
            })
        }
        guard case .recoveryRequired(let recovery) = try await cancelled.value else { return XCTFail("Expected cancellation") }
        XCTAssertEqual(recovery.failure.code, .cancelled)
        XCTAssertEqual(recovery.protectedFiles.count, 1)
        XCTAssertNil(recovery.commit)
        XCTAssertTrue(f.peer.submissions.isEmpty)
        try await f.assertUnchanged(request, in: store)
        try await store.close()
    }

    func testSubstitutedGenerationIsRejectedBeforeFirstPortalEffect() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, sources: .new)
        let valid = try await f.commands(request)
        let bad = MainAndExtensionProfiles.Generation(target: valid[2].target, command: valid[1].command, effect: valid[1].effect)
        await f.expect(.invalidInput) { _ = try await f.acquire(store, request, commands: [valid[0], valid[1], bad]) }
        let wrongTarget = MainAndExtensionProfiles.Generation(target: valid[2].target, command: valid[1].command, effect: valid[1].effect)
        let otherTarget = MainAndExtensionProfiles.Generation(target: valid[1].target, command: valid[2].command, effect: valid[2].effect)
        await f.expect(.staleGeneration) {
            _ = try await f.acquire(store, request, commands: [valid[0], otherTarget, wrongTarget])
        }
        XCTAssertTrue(f.peer.submissions.isEmpty)
        try await f.assertUnchanged(request, in: store)
        try await store.close()
    }

    func testRenewalRefusesAnExistingProfileKeyForAnotherBundleBeforeDispatch() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let request = try await f.request(store, policy: .removeAll, sources: .new)
        let commands = try await f.commands(request, renewing: true, wrongProfile: true)
        await f.expect(.staleGeneration) { _ = try await f.acquire(store, request, commands: commands) }
        XCTAssertTrue(f.peer.submissions.isEmpty)
        try await f.assertUnchanged(request, in: store)
        try await store.close()
    }

    func testRenewalKeepsTheInstalledSignerAndFullResignBindsTheArtifactStage() async throws {
        let f = try ProfileWorkflowFixture()
        defer { f.cleanup() }
        let store = try await f.open()
        let renewal = try await f.request(store, kind: .profileRefresh, sources: .new)
        let renewalCommands = try await f.commands(renewal, renewing: true)
        let first = try await f.acquire(store, renewal, commands: renewalCommands)
        let renewed = try f.prepared(first)
        XCTAssertEqual(renewed.profiles.assignments.map(\.targetPath), f.targets.map(\.path))
        XCTAssertTrue(renewed.profiles.assignments.allSatisfy {
            $0.profile.certificateIDs == [f.selection.signingKey.certificateID]
        })
        let incompatible = try await f.request(store, kind: .profileRefresh, sources: .retained, changedSigner: true)
        await f.expect(.staleGeneration) { _ = try await f.acquire(store, incompatible) }
        let resign = try await f.request(store, kind: .fullResign, sources: .retained, changedSigner: true)
        let second = try await f.acquire(store, resign)
        let resigned = try f.prepared(second)
        XCTAssertTrue(resigned.profiles.assignments.allSatisfy {
            $0.profile.certificateIDs == [resign.plan.authorization.identity.signingKey.certificateID]
        })
        // Only the profile-generation Portal route ran. Full resign selected
        // new signer-bound material without invoking device, signing or upload work.
        XCTAssertEqual(f.peer.submissions.count, f.targets.count)
        XCTAssertTrue(f.peer.submissions.allSatisfy { $0.url.path.hasSuffix("/downloadTeamProvisioningProfile.action") })
        XCTAssertEqual(resigned.profiles.revision, try renewed.commit.resultingRevision?.successor().value)
        try await store.close()
    }
}

private struct ProfileWorkflowFixture: Sendable {
    enum Sources { case new, retained, shared }
    enum BadProfile: CaseIterable, Sendable { case device, certificate, expiry, trust }

    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let base: ArtifactRepositoryFixture
    let scope: AccountTeamScope
    let operation: OperationIdentity
    let session: SessionLease
    let reading: SessionLease
    let writing: SessionLease
    let schema: StoreSchema
    let peer: ProfileWorkflowPeer
    let targets: [BundleTarget]
    let artifact: ArtifactRef
    let manifest: BundleManifest
    let installed: InstalledApplicationKey
    let profiles: [ProvisioningProfile]
    let replacementProfiles: [ProvisioningProfile]
    let shared: ProvisioningProfile
    let device: PortalDeviceDescriptor
    let selection: IdentitySelection
    let replacement: IdentitySelection
    let digest: ByStoreDomain.SHA256Digest
    let files: ProtectedFileStore
    let appIDs: [PortalAppIDDescriptor]
    let existingProfiles: [PortalProfileDescriptor]
    let certificate: PortalCertificateDescriptor
    let candidates: [ProfileID: ArtifactRef]
    var team: AccountTeamKey { device.key.accountTeam }
    var clock: ArtifactRepositoryClock { base.clock }
    var deadline: MonotonicDeadline { base.deadline }

    init(extensionEntitlement: Bool = false) throws {
        let base = try ArtifactRepositoryFixture(teamScoped: true)
        self.base = base
        let teamScope = try XCTUnwrap(base.team)
        let team = AccountTeamKey(accountID: teamScope.accountID, appleTeamID: try XCTUnwrap(teamScope.teamID))
        let baseID = "org.example.private.main"
        let mainPath = try BundleRelativePath(rawValue: "Payload/Private.app")
        let empty = try ProvisioningEntitlements(entries: [])
        let main = try BundleTarget(path: mainPath, kind: .application, originalBundleID: .init(baseID),
            effectiveBundleID: .init(baseID), entitlements: empty)
        let extensions = try ["First", "Second"].map { name in
            let entitlements = extensionEntitlement && name == "Second"
                ? try ProvisioningEntitlements(entries: [.init(key: "private-extension-entitlement", value: .boolean(true))])
                : empty
            return try BundleTarget(path: BundleRelativePath(rawValue: mainPath.rawValue + "/PlugIns/" + name + ".appex"),
                kind: .appExtension, parentPath: mainPath, originalBundleID: .init(baseID + "." + name),
                effectiveBundleID: .init(baseID + "." + name), entitlements: entitlements)
        }
        let targets = [main] + extensions
        self.targets = targets
        let installed = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: main.effectiveBundleID)
        self.installed = installed
        let scope = try AccountTeamScope(scope: .init(installationID: base.installation, accountID: team.accountID,
            teamID: team.appleTeamID, deviceID: installed.deviceID, appID: .installed(installed)),
            generations: .init(account: .init(rawValue: 1), session: .init(rawValue: 1), team: .init(rawValue: 1),
                               device: .init(rawValue: 1)))
        self.scope = scope
        operation = base.newOperation()
        schema = try StoreSchema(id: base.schemaID, version: PrivateStore.configurationWriterSchemaVersion,
                                 minimumReadableVersion: 1)

        let reference = try SessionReference(sessionID: .init(UUID()), accountID: team.accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            providerPolicy: .init(providerID: .init("profile-fixture"), revision: .init(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: base.installation, accountID: team.accountID),
            generations: .init(account: reference.accountGeneration, session: reference.sessionGeneration),
            protectionClass: .accountCredential)
        func lease(_ purpose: ApplePurpose) throws -> SessionLease {
            try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: purpose,
                credentialReference: credentials, deadline: base.deadline, issuedAt: base.clock.now())
        }
        session = try lease(.provisioning)
        reading = try lease(.portalRead)
        writing = try lease(.portalMutation)

        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x7f, count: 32))
        self.digest = digest
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")), byteCount: 34,
                                       storageReferenceID: UUID())
        self.artifact = artifact
        let nodes = try targets.map {
            try ManifestTarget(path: $0.path, kind: $0.kind == .application ? .mainApplication : .appExtension,
                parentPath: $0.parentPath, originalBundleID: $0.originalBundleID,
                executablePath: .init(rawValue: $0.path.rawValue + "/Private"), executableDigest: digest,
                infoPlistDigest: digest, byteCount: 1)
        }
        manifest = try BundleManifest(id: .init(digest: digest), artifactID: artifact.id, revision: 1,
            originalMainBundleID: main.originalBundleID, targets: nodes, platform: .init("ios"), expandedByteCount: 3)
        let device = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "DEVICE-KEY"),
            identifier: .init(rawValue: "PRIVATE-PROFILE-DEVICE"), displayName: .init(rawValue: "Fixture"),
            status: .enabled, version: .unversioned)
        self.device = device
        let keyGenerations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        func signer(_ bytes: UInt8) throws -> IdentitySelection {
            let hash = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: bytes, count: 32))
            let key = SigningIdentityKey(certificateID: .init(digest: hash), keyID: .init(UUID()),
                publicKeyFingerprint: .init(digest: hash), accountTeam: team)
            return try IdentitySelection(identityID: .init(UUID()), signingKey: key, keyOwner: .team(team),
                keyGenerations: keyGenerations, policy: .init(use: .appleService, requiresTrustedIssuer: true,
                    requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        }
        let selection = try signer(0x10)
        self.selection = selection
        let replacement = try signer(0x11)
        self.replacement = replacement
        let certificate = try PortalCertificateDescriptor(key: .init(accountTeam: team, kind: .certificate, resourceID: "CERT-KEY"),
            certificateID: selection.signingKey.certificateID, publicKeyFingerprint: selection.signingKey.publicKeyFingerprint,
            status: .active, version: .unversioned, expiresAt: Self.wall.addingTimeInterval(3_600))
        self.certificate = certificate
        let appIDs = try targets.enumerated().map { index, target in
            try PortalAppIDDescriptor(recordID: .init(UUID()), key: .init(accountTeam: team, kind: .appID, resourceID: "APP-\(index)"),
                bundleIdentifier: .init(rawValue: target.effectiveBundleID.rawValue), displayName: .init(rawValue: "Fixture"),
                capabilities: target.capabilities, appGroupKeys: [], version: .unversioned)
        }
        self.appIDs = appIDs
        let existingProfiles = try appIDs.map { app in
            try PortalProfileDescriptor(key: .init(accountTeam: team, kind: .profile,
                resourceID: "EXISTING-" + app.key.resourceID.rawValue), profileID: .init(digest: digest),
                profileUUID: UUID(), bundleIdentifier: app.bundleIdentifier, certificateIDs: [selection.signingKey.certificateID],
                certificateKeys: [certificate.key], deviceKeys: [device.key], appGroupKeys: [], version: .unversioned,
                expiresAt: Self.wall.addingTimeInterval(-1))
        }
        self.existingProfiles = existingProfiles

        var sources: [ArtifactID: Data] = [:]
        var candidates: [ProfileID: ArtifactRef] = [:]
        var outputs: [ProvisioningProfile] = []
        for index in 0...targets.count * 2 {
            // The test reader supplies synthetic verified metadata. It exercises
            // digest/file binding and does not claim cryptographic CMS qualification.
            let bytes = Data("private-CMS-fixture-\(index)".utf8)
            let id = try ProfileID(digest: .init(bytes: Data(SHA256.hash(data: bytes))))
            let artifact = try ArtifactRef(id: .init(digest: .init(digest: id.digest), kind: .init("profile")),
                byteCount: UInt64(bytes.count), storageReferenceID: UUID())
            sources[artifact.id] = bytes
            candidates[id] = artifact
            let target = index == targets.count ? main : targets[index % (targets.count + 1)]
            let pattern: ProfileBundlePattern = index == targets.count
                ? .descendants(of: .init("org.example.private")) : .exact(target.effectiveBundleID)
            outputs.append(try Self.profile(for: target, id: id, bundle: pattern, team: team, device: device.identifier,
                signer: index > targets.count ? replacement : selection))
        }
        profiles = Array(outputs.prefix(targets.count))
        shared = outputs[targets.count]
        replacementProfiles = Array(outputs.suffix(targets.count))
        self.candidates = candidates
        files = ProtectedFileStore(rootURL: base.root.appendingPathComponent("m07-files"), installationID: base.installation,
            sourceAccess: ProfileWorkflowSources(bytes: sources), clock: base.clock)
        peer = ProfileWorkflowPeer(clock: base.clock, apps: appIDs, device: device, certificate: certificate,
            existing: existingProfiles,
            profiles: Dictionary(uniqueKeysWithValues: zip(targets.map(\.effectiveBundleID), profiles)))
    }

    func cleanup() { base.cleanup() }
    func open(fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        try await base.open(version: schema.version, fault: fault)
    }
    func revision(_ store: PrivateStore) async throws -> StoreRevision {
        try await store.revision(for: scope.scope, generations: scope.generations)
    }
    func owner(_ store: PrivateStore) -> ProvisioningRepository {
        ProvisioningRepository(store: store, schema: schema, files: files, rootID: base.rootID, clock: clock, wallNow: { Self.wall })
    }

    func request(_ store: PrivateStore, policy: M08AppExtensionCustomization = .keepAll, kind: OperationKind = .install,
                 sources: Sources, changedSigner: Bool = false) async throws -> MainAndExtensionProfiles.Request {
        let chosen = changedSigner ? replacement : selection
        let currentOperation: OperationIdentity = changedSigner ? base.newOperation() : operation
        let context = try FrozenContext(operationID: currentOperation.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 0), generations: scope.generations,
            deadline: .init(instant: Self.wall.addingTimeInterval(60)), interactionPolicy: .foreground,
            planDigests: .init(artifact: .init(digest: digest), profile: .init(digest: digest)))
        let plan = try OperationPlan(kind: kind, context: context, requestID: XCTUnwrap(currentOperation.requestID),
            version: .init(revision: 1, digest: digest), deadline: deadline)
        let certificateMetadata = try CertificateMetadata(certificateID: chosen.signingKey.certificateID,
            publicKeyFingerprint: chosen.signingKey.publicKeyFingerprint, subject: nil, issuer: nil, teamClaim: team,
            remoteCertificateID: nil, validity: .init(notBefore: Self.wall.addingTimeInterval(-30),
                notAfter: Self.wall.addingTimeInterval(3_600)), issuerTrust: .trusted,
            revocation: .init(status: .good, evidenceLevel: .independentlyObserved, observedAt: Self.wall))
        let report = try IdentityReport(identityID: chosen.identityID, signingKey: chosen.signingKey, keyOwner: chosen.keyOwner,
            scope: scope.scope, generations: chosen.keyGenerations, revision: .init(rawValue: 1),
            lifecycleStatus: .active, keyAvailability: .available, keyCorrespondence: .verified, certificate: certificateMetadata,
            profileMembership: .init(status: .none, profileIDs: []), observedAt: Self.wall)
        let selected = policy == .removeAll ? Array(targets.prefix(1)) : targets
        let overrides: [ProfileOverrideReference] = sources == .shared
            ? [.init(accountTeam: team, targetPath: targets[0].path, profileID: shared.profileID)] : []
        func snapshot(_ kind: PortalResourceKind, _ rows: [PortalResource]) throws -> PortalSnapshot {
            try .init(scope: scope, kind: kind, revision: .init(rawValue: 1), page: .init(), resources: rows, fetchedAt: Self.wall)
        }
        let request = try ProvisionRequest(scope: scope, expectedDevice: device.identifier, identity: chosen,
            identityReport: report, targetGraph: selected, profileOverrides: overrides,
            portalSnapshots: [snapshot(.appID, appIDs.map(PortalResource.appID)),
                snapshot(.device, [.device(device)]), snapshot(.certificate, [.certificate(certificate)]),
                snapshot(.profile, existingProfiles.map(PortalResource.profile))],
            operation: currentOperation, context: context, deadline: deadline)
        let authorization = BundleAuthorizationPlan(request: request, planRevision: .init(digest: digest))
        let provision = try ProvisionPlan(authorization: authorization, profileSources: selected.enumerated().map { i, target in
            let source: ProfileSource
            switch sources {
            case .new: source = .acquireNew
            case .retained: source = .exactReusableProfile((changedSigner ? replacementProfiles : profiles)[i].profileID)
            case .shared: source = i == 0 ? .exactOverride(shared.profileID) : .acquireNew
            }
            return .init(targetPath: target.path, source: source)
        })
        let input: MainAndExtensionProfiles.Targets
        if kind == .profileRefresh {
            input = .installed(try installedRecord())
        } else {
            let stage = try StageLease(id: UUID(), source: artifact, manifest: manifest, operation: currentOperation,
                context: context, deadline: deadline, stageRevision: 1, issuedAt: clock.now())
            let settingScope = try SettingScope(installationID: base.installation)
            let row = ConfigurationSetting(identity: .init(id: try SettingID("SET-048"), scope: settingScope),
                value: try SettingValue(string: policy.rawValue), businessOwner: .artifacts)
            let configuration = try ConfigSnapshot(id: .init(scope: settingScope.identity, schemaVersion: 1,
                revision: context.configurationRevision), scope: settingScope, settings: [row])
            let global = try await M08Settings.loadGlobalConfiguration(from: ProfileWorkflowConfiguration(snapshot: configuration),
                expectedScope: settingScope, expectedRevision: context.configurationRevision)
            let choice = try AppExtensionPolicy(stage: stage, manifest: manifest, configuration: .init(configuration: global),
                                                context: context, at: clock.now())
            let resolved = try choice.resolve(stage: stage, context: context, revision: 1, at: clock.now())
            input = .customized(resolved, stage: stage)
        }
        return try .init(plan: provision, operation: plan, targets: input, expectedRevision: await revision(store), batchID: UUID())
    }

    private func installedRecord() throws -> InstalledApplicationRecord {
        let main = targets[0]
        let signer = InstalledSignerReference(identityID: selection.identityID, signingKey: selection.signingKey)
        let bindings = try targets.map { target in
            try InstalledProfileBinding(scope: scope, application: installed, device: device.identifier,
                target: target, profileID: ProfileID(digest: digest), profileUUID: UUID(), identity: selection,
                certificateID: selection.signingKey.certificateID, revision: .init(rawValue: 1))
        }
        let extensions = try targets.dropFirst().map {
            try InstalledExtensionRecord(path: $0.path, parentPath: main.path, originalBundleID: $0.originalBundleID,
                                         effectiveBundleID: $0.effectiveBundleID, profileID: .init(digest: digest))
        }
        return try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: installed,
            revision: .init(rawValue: 1), scope: scope.scope, mainBundlePath: main.path, originalMainBundleID: main.originalBundleID,
            extensions: extensions, signer: signer, profileBindings: bindings, version: "1", build: "1",
            installedAt: Self.wall.addingTimeInterval(-120), activity: .active, evidence: .init(level: .independentlyObserved))
    }

    func commands(_ request: MainAndExtensionProfiles.Request, renewing: Bool = false,
                  wrongProfile: Bool = false) async throws -> [MainAndExtensionProfiles.Generation] {
        let authority = PortalReadAuthority(lease: writing, configuration: request.operation.context.configurationRevision, program: .free)
        let identity = request.plan.authorization.operation
        var output: [MainAndExtensionProfiles.Generation] = []
        for target in request.plan.authorization.targets {
            let index = try XCTUnwrap(targets.firstIndex(of: target))
            let key = renewing ? existingProfiles[wrongProfile ? 1 : index].key
                : try PortalResourceKey(accountTeam: team, kind: .profile, resourceID: "TARGET-\(index)")
            let spec = try PortalProfileSpecification(appIDKey: appIDs[index].key, certificateKeys: [certificate.key],
                deviceKeys: [device.key], appGroupKeys: [], bundleIdentifier: appIDs[index].bundleIdentifier,
                approvedEntitlements: target.entitlements)
            let effectID = EffectID(UUID())
            func command(_ prior: ByStoreDomain.SHA256Digest) throws -> PortalCommand {
                try PortalCommand(scope: scope, operation: identity, effectID: effectID,
                    mutation: renewing ? .updateProfile(key: key, specification: spec) : .createProfile(key: key, specification: spec),
                    preconditions: [.init(key: key, expectedRevision: nil)],
                    expectedPriorStateDigest: prior, desiredStateDigest: profiles[index].profileID.digest, observedPolicy: .profileGeneration)
            }
            func effect(_ prior: ByStoreDomain.SHA256Digest) -> EffectIntent {
                .init(operationID: identity.operationID, effectID: effectID, attemptID: identity.attemptID,
                    planVersion: request.operation.version, kind: .portalMutation, scope: scope.scope, generations: scope.generations,
                    subjectIDs: [.team(team), key.evidenceSubject], desiredDigest: profiles[index].profileID.digest,
                    priorDigest: prior, deadline: deadline, requiresObservation: true)
            }
            let initial = try command(digest)
            let observation = try await peer.inspect(initial, effect: effect(digest), authority: authority)
            let wire = try SideSignPortalMutations.request(for: initial, effect: effect(digest), authority: authority,
                                                          facts: observation.facts, now: clock.now())
            let prior = try observation.digest(submission: wire, command: initial)
            output.append(.init(target: target.path, command: try command(prior), effect: effect(prior)))
        }
        return output
    }

    func acquire(
        _ store: PrivateStore, _ request: MainAndExtensionProfiles.Request, commands: [MainAndExtensionProfiles.Generation] = [],
        session: SessionLease? = nil, clock: (any MonotonicClock)? = nil, observeDraft: Bool = true,
        transform: @escaping @Sendable (MainAndExtensionProfiles.Material, BundleTarget) throws -> MainAndExtensionProfiles.Material? = { value, _ in value }
    ) async throws -> MainAndExtensionProfiles.Result {
        let writer = owner(store)
        let revision = request.operation.context.configurationRevision
        let writeAuthority = PortalReadAuthority(lease: writing, configuration: revision, program: .free)
        let readAuthority = PortalReadAuthority(lease: reading, configuration: revision, program: .free)
        let settings = try SettingScope(installationID: base.installation)
        let portal = SideSignPortalAdapter(transport: peer, readAuthority: { lease in
            if lease == writing { return writeAuthority }
            if lease == reading { return readAuthority }
            throw PortalTransportFailure.make(.staleGeneration)
        }, clock: self.clock, wallTime: { Self.wall }, recordID: { _ in .init(UUID()) },
            mutationAdmission: ScopedPortalMutationAdmission(store: store, schema: schema, configurationScope: settings,
                exchange: peer, fence: peer, clock: self.clock, wallTime: { Self.wall }))
        let workflow = MainAndExtensionProfiles(portal: portal, clock: clock ?? self.clock, wallTime: { Self.wall },
            requireCurrent: { request, lease in
                guard request.plan.authorization.scope == scope, lease == self.session else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: scope.scope)
                }
            },
            read: { source, target, request, lease in
                let id: ProfileID
                switch source {
                case .retained(let value):
                    guard lease == self.session else { throw PortalTransportFailure.make(.staleGeneration) }
                    id = value
                    if let present = try await writer.historicalProfile(id, scope: scope, deadline: deadline) {
                        guard !present.retired else { return nil }
                        return try transform(.init(profile: present.profile, file: present.file), target)
                    }
                case .issued(let key, let value, let receipt):
                    let index = try XCTUnwrap(targets.firstIndex(of: target))
                    guard ["READBACK-APP-\(index)", "EXISTING-APP-\(index)"].contains(key.resourceID.rawValue),
                          receipt.scope == scope, lease == reading else {
                        throw PortalTransportFailure.make(.integrityFailure)
                    }
                    id = value
                }
                let selected = request.plan.authorization.identity
                let profile: ProvisioningProfile
                if id == shared.profileID {
                    profile = shared
                } else if selected == selection {
                    profile = try XCTUnwrap(profiles.first { $0.profileID == id })
                } else {
                    profile = try XCTUnwrap(replacementProfiles.first { $0.profileID == id })
                }
                let file = try await promote(id, operation: request.plan.authorization.operation)
                return try transform(.init(profile: profile, file: file), target)
            },
            save: { profiles, plan, files, batch, expected in
                try await writer.save(profiles, against: plan, protectedFiles: files, batchID: batch, expected: expected)
            },
            readDraft: { request, revision in
                guard observeDraft else { return nil }
                return try await readDraft(request, revision: revision, in: store)
            })
        return try await workflow.acquire(request, session: session ?? self.session, generation: commands,
            mutationSession: commands.isEmpty ? nil : writing, readSession: commands.isEmpty ? nil : reading)
    }

    private func promote(_ id: ProfileID, operation: OperationIdentity) async throws -> ProtectedFileReference {
        let artifact = try XCTUnwrap(candidates[id])
        let stage = try ProtectedFileStage(id: UUID(), source: .artifact(artifact), operation: operation, scope: scope.scope,
            generations: scope.generations, digest: id.digest, byteCount: artifact.byteCount, deadline: deadline)
        let grant = try FileScope(rootID: base.rootID, owner: .provisioning, operation: operation, scope: scope.scope,
            generations: scope.generations, allowedActions: [.write, .rename], deadline: deadline)
        guard case .staged(let file) = try await files.files(.stage(stage), authorization: grant).outcome,
              case .promoted(let protected) = try await files.files(.promote(file, expectedRevision: file.revision),
                                                                     authorization: grant).outcome else {
            throw CocoaError(.fileWriteUnknown)
        }
        return protected
    }

    func readDraft(_ request: MainAndExtensionProfiles.Request, revision: UInt64, in store: PrivateStore) async throws -> ProfileSet? {
        let record = try await owner(store).historicalDraft(request.plan.authorization.operation, revision: revision,
                                                              scope: scope, deadline: deadline)
        guard let record, record.hasExactFileBindings else { return nil }
        return record.profiles
    }

    func assertUnchanged(_ request: MainAndExtensionProfiles.Request, in store: PrivateStore,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let result = try await revision(store)
        XCTAssertEqual(result, request.expectedRevision, file: file, line: line)
        let draft = try await readDraft(request, revision: result.successor().value, in: store)
        XCTAssertNil(draft, file: file, line: line)
    }

    func prepared(_ result: MainAndExtensionProfiles.Result, file: StaticString = #filePath, line: UInt = #line) throws
    -> MainAndExtensionProfiles.Prepared {
        switch result {
        case .prepared(let prepared): return prepared
        case .recoveryRequired(let recovery):
            XCTFail("Unexpected profile recovery \(recovery.failure.code)", file: file, line: line)
            throw recovery.failure
        }
    }

    func expect(_ code: FailureCode, _ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected typed refusal", file: file, line: line) }
        catch let failure as Failure { XCTAssertEqual(failure.code, code, file: file, line: line) }
        catch { XCTFail("Unexpected error type", file: file, line: line) }
    }

    func profile(for target: BundleTarget, id: ProfileID, rejection: BadProfile? = nil) throws -> ProvisioningProfile {
        try Self.profile(for: target, id: id, bundle: .exact(target.effectiveBundleID), team: team, device: device.identifier,
                         signer: selection, rejection: rejection)
    }

    private static func profile(
        for target: BundleTarget, id: ProfileID, bundle: ProfileBundlePattern, team: AccountTeamKey,
        device: PortalDeviceIdentifier, signer: IdentitySelection, rejection: BadProfile? = nil
    ) throws -> ProvisioningProfile {
        let other = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x14, count: 32))
        let trusted = rejection != .trust
        return try ProvisioningProfile(profileID: id, profileUUID: UUID(), accountTeam: team, bundlePattern: bundle,
            createdAt: wall.addingTimeInterval(-20), expiresAt: wall.addingTimeInterval(rejection == .expiry ? -1 : 3_600),
            certificateIDs: [rejection == .certificate ? .init(digest: other) : signer.signingKey.certificateID],
            deviceIdentifiers: rejection == .device ? [] : [device], appGroups: target.appGroups,
            capabilities: target.capabilities.filter(\.enabled).map(\.identifier), entitlements: target.entitlements,
            signatureTrust: trusted ? .cryptographicallyVerified : .unverified,
            trustEvidence: trusted ? .init(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: wall) : nil)
    }
}

private struct ProfileWorkflowConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { snapshot }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.featureUnsupported) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
}

private struct ProfileWorkflowSources: ProtectedFileSourceAccess {
    let bytes: [ArtifactID: Data]
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source, let data = bytes[artifact.id] else { throw CocoaError(.fileReadNoSuchFile) }
        try data.withUnsafeBytes(body)
    }
}

private struct ExpiredProfileClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 20_000_000_000) }
}

private final class ProfileWorkflowPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    let clock: ArtifactRepositoryClock
    let facts: SideSignPortalMutationFacts
    let profiles: [EffectiveBundleID: ProvisioningProfile]
    private let lock = NSLock()
    private var sent: [PortalWireRequest] = []
    private var interrupted: (EffectiveBundleID, EffectCertainty)?
    var submissions: [PortalWireRequest] { lock.withLock { sent } }

    init(clock: ArtifactRepositoryClock, apps: [PortalAppIDDescriptor], device: PortalDeviceDescriptor,
         certificate: PortalCertificateDescriptor, existing: [PortalProfileDescriptor],
         profiles: [EffectiveBundleID: ProvisioningProfile]) {
        self.clock = clock
        self.profiles = profiles
        var resources = Dictionary(uniqueKeysWithValues: apps.map { ($0.key, PortalResource.appID($0)) })
        resources[device.key] = .device(device)
        resources[certificate.key] = .certificate(certificate)
        for profile in existing { resources[profile.key] = .profile(profile) }
        facts = .init(resources: resources, appGroupMembership: [])
    }

    func interrupt(_ target: BundleTarget, certainty: EffectCertainty) {
        lock.withLock { interrupted = (target.effectiveBundleID, certainty) }
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        throw PortalTransportFailure.make(.unavailable)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let key = try XCTUnwrap(command.resourceKeys.first)
        let visibility: PortalResourceRevisionObservation.State
        if case .createProfile = command.mutation { visibility = .absent } else { visibility = .present(.unversioned) }
        let now = ProfileWorkflowFixture.wall
        return try .init(authority: authority, route: .generateTeamProfile,
            snapshot: .init(scope: command.scope, resources: [.init(key: key, state: visibility)], observedAt: now),
            facts: facts, quota: .init(code: .init(rawValue: "profile-quota"), observedValue: 0, limit: 10,
                                     evidenceLevel: .independentlyObserved, observedAt: now),
            dependentKeys: [], naturalKeyAbsent: true, requestID: .init(UUID()), started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let decision = disclosure.decision
        return .init(requestID: decision.id, operationID: decision.operationID, attemptID: decision.attemptID,
                     generations: decision.generations, choice: .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        .init(requestID: request.id) {
            self.lock.withLock { self.sent.append(request) }
            return PortalMutationResponse {
                .init(requestID: request.id, url: request.url, status: 200, body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        let key: PortalResourceKey
        let spec: PortalProfileSpecification
        switch command.mutation {
        case .createProfile(let target, let payload), .updateProfile(let target, let payload): (key, spec) = (target, payload)
        default: throw PortalTransportFailure.make(.integrityFailure)
        }
        let profile = try XCTUnwrap(profiles[spec.bundleIdentifier.value])
        let state = lock.withLock { interrupted }.flatMap { $0.0 == spec.bundleIdentifier.value ? $0.1 : nil }
        if state == .unknown { throw PortalTransportFailure.make(.transportFailure) }
        let created: PortalResourceKey?
        if case .createProfile = command.mutation {
            created = try PortalResourceKey(accountTeam: key.accountTeam, kind: .profile,
                                             resourceID: "READBACK-" + spec.appIDKey.resourceID.rawValue)
        } else { created = nil }
        return .init(resources: [.init(key: key, state: .present(version: .unversioned, stateDigest: profile.profileID.digest),
                                      createdResource: created)], verifiedProfile: state == .partial ? nil : profile)
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        try await body()
    }
}
