@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTOPS0010Tests: XCTestCase {
    func testInstalledExtensionBindingBelongsToItsParentSlot() throws {
        let fixture = try InstalledDetailsFixture()
        let binding = try fixture.binding(for: fixture.widget)
        let record = try fixture.record(bindings: [binding])
        XCTAssertEqual(binding.target.effectiveBundleID, record.extensions.first?.effectiveBundleID)
        XCTAssertNotEqual(binding.target.effectiveBundleID, record.key.effectiveBundleID)
        XCTAssertEqual(binding.application, record.key)
        XCTAssertEqual(binding.target.parentPath, record.mainBundlePath)
    }

    func testInstalledRecordRejectsWrongExtensionOrProfileUnderTheSameParent() throws {
        let f = try InstalledDetailsFixture()
        let wrongTarget = try BundleTarget(path: f.widget.path, kind: .appExtension, parentPath: f.main.path,
            originalBundleID: f.widget.originalBundleID, effectiveBundleID: .init("example.private.wrong"),
            entitlements: f.widget.entitlements)
        XCTAssertThrowsError(try f.record(bindings: [f.binding(for: wrongTarget)])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try f.record(bindings: [f.binding(for: f.widget, profileID: f.mainProfileID)])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertEqual(try f.record(bindings: [], widgetVersion: String(repeating: "v", count: 128)).extensions.first?.version?.utf8.count, 128)
        XCTAssertThrowsError(try f.record(bindings: [], widgetVersion: String(repeating: "v", count: 129))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testEarliestExtensionDateAndVersionSurviveExactOwnerStoreReopen() async throws {
        let storage = try ArtifactRepositoryFixture()
        defer { storage.cleanup() }
        let f = try InstalledDetailsFixture(installation: storage.installation)
        let schema = try StoreSchema(id: storage.schemaID, version: PrivateStore.appManagementWriterSchemaVersion, minimumReadableVersion: 1)
        let fence = f.fence()
        let targets = [f.main, f.widget]
        let payloads = Dictionary(uniqueKeysWithValues: targets.map { (UUID(), InstalledDetailsFixture.bytes(for: $0)) })
        let files = ProtectedFileStore(rootURL: storage.root.appendingPathComponent("profiles"),
            installationID: storage.installation, sourceAccess: InstalledProfileBytes(bytes: payloads), clock: f.clock)
        let record = try f.record(bindings: targets.map { try f.binding(for: $0) })
        let store = try await f.openStore(storage, schema)
        let provisioning = ProvisioningRepository(store: store, schema: schema, files: files,
            rootID: storage.rootID, clock: f.clock, wallNow: { f.time })
        try await f.saveProfile(f.main, in: provisioning, store: store, files: files, root: storage.rootID, bytes: payloads)
        try await f.saveProfile(f.widget, in: provisioning, store: store, files: files, root: storage.rootID, bytes: payloads)
        let owner = try AppManagementRepository(store: store, schema: schema, installationID: storage.installation,
                                                 generations: fence, clock: f.clock)
        let installedOperation = try await f.commitInstall(record, owner: owner)
        try await store.close()

        let reopened = try await f.openStore(storage, schema)
        let reopenedOwner = try AppManagementRepository(store: reopened, schema: schema, installationID: storage.installation,
                                                         generations: fence, clock: f.clock)
        let reopenedProvisioning = ProvisioningRepository(store: reopened, schema: schema, files: files,
            rootID: storage.rootID, clock: f.clock, wallNow: { f.time })
        let before = try await reopened.recoveryStoreRevision(schema: schema)
        let flow = f.flow(fence: fence, read: reopenedOwner.record,
            profile: { id, scope, deadline in
                guard let result = try await reopenedProvisioning.historicalProfile(id, scope: scope, deadline: deadline) else { return nil }
                return (result.profile, result.retired)
            }, identity: { _, _, _, _ in try f.identity() }, operation: { id, scope, generations, deadline in
                try await reopenedOwner.recoverySnapshot(id, scope: scope, generations: generations, deadline: deadline)
            })
        let inspected = try await flow.inspect(f.expectation(record), context: f.context, operationID: installedOperation.operationID)
        let details = try XCTUnwrap(inspected)
        XCTAssertEqual(details.record, record)
        XCTAssertEqual(details.record.extensions.first?.version, "Private-Widget-Version")
        XCTAssertEqual(details.profileDates.map(\.profileID), [f.mainProfileID, f.widgetProfileID])
        XCTAssertEqual(details.profileDates.map(\.expiresAt), [f.time.addingTimeInterval(7_200), f.time.addingTimeInterval(1_800)])
        XCTAssertEqual(details.profileExpiration, .complete(earliest: f.time.addingTimeInterval(1_800)))
        XCTAssertEqual(details.certificate?.expiration.result, .valid)
        XCTAssertEqual(details.certificate?.recordedRevocation.status, .unknown)
        XCTAssertEqual(details.operation, installedOperation)
        XCTAssertEqual(details.presence, .unknown)
        let after = try await reopened.recoveryStoreRevision(schema: schema)
        XCTAssertEqual(after, before)
        XCTAssertEqual(details.record.expiresAt, record.expiresAt)
        f.assertRedacted(details)
        f.assertRedacted(details.profileDates)
        try await reopened.close()
    }

    func testProfileRenewalChangesOnlyAnIndependentlyObservedExtensionProfile() async throws {
        for (observedProfile, changedVersion) in [(true, false), (false, false), (true, true)] {
            let storage = try ArtifactRepositoryFixture()
            defer { storage.cleanup() }
            let f = try InstalledDetailsFixture(installation: storage.installation)
            let schema = try StoreSchema(id: storage.schemaID, version: PrivateStore.appManagementWriterSchemaVersion,
                                         minimumReadableVersion: 1)
            let store = try await f.openStore(storage, schema)
            let owner = try AppManagementRepository(store: store, schema: schema, installationID: storage.installation,
                                                    generations: f.fence(), clock: f.clock)
            let prior = try f.record(bindings: [f.binding(for: f.main), f.binding(for: f.widget)])
            _ = try await f.commitInstall(prior, owner: owner)
            let renewedProfileID = ProfileID(digest: try InstalledDetailsFixture.digest(67))
            let renewed = try f.record(bindings: [f.binding(for: f.main), f.binding(for: f.widget, profileID: renewedProfileID, assignmentRevision: 2, profileUUID: UUID())],
                revision: 2, widgetVersion: changedVersion ? "Private-Different-Widget-Version" : prior.extensions.first?.version,
                extensionProfile: renewedProfileID)
            if observedProfile && !changedVersion {
                let terminal = try await f.commitInstall(renewed, owner: owner, kind: .profileRefresh, previous: prior,
                                                          observedProfile: renewedProfileID)
                XCTAssertEqual(terminal.state, .succeeded)
                let committed = try await owner.record(f.installedID, scope: f.scope, generations: f.generations, deadline: f.context.deadline)
                XCTAssertEqual(committed, renewed)
                XCTAssertEqual(committed?.extensions.first?.version, prior.extensions.first?.version)
                XCTAssertEqual(committed?.extensions.first?.profileID, renewedProfileID)
            } else {
                await f.expect(.userRejected) {
                    _ = try await f.commitInstall(renewed, owner: owner, kind: .profileRefresh, previous: prior,
                                                   observedProfile: observedProfile ? renewedProfileID : nil)
                }
                let committed = try await owner.record(f.installedID, scope: f.scope, generations: f.generations, deadline: f.context.deadline)
                XCTAssertEqual(committed, prior)
            }
            try await store.close()
        }
    }

    func testMissingTargetMetadataPreservesKnownDatesWithoutClaimingCompleteCoverage() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [f.binding(for: f.main), f.binding(for: f.widget)], activity: .inactive, widgetVersion: nil)
        let flow = f.flow(read: { _, _, _, _ in record }, profile: { id, _, _ in
            id == f.mainProfileID ? (try f.profile(f.main), false) : nil
        })
        let result = try await flow.inspect(f.expectation(record), context: f.context)
        let details = try XCTUnwrap(result)
        XCTAssertEqual(details.profileExpiration, .incomplete(earliestKnown: f.time.addingTimeInterval(7_200)))
        XCTAssertEqual(details.profileDates.count, 1)
        XCTAssertEqual(details.record.activity, .inactive)
        XCTAssertNil(details.record.extensions.first?.version)
        XCTAssertNil(details.certificate)
        XCTAssertNil(details.operation)
    }

    func testRetiredAndExpiredProfilesRemainHistoricalDuringCertificateRevocation() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [f.binding(for: f.main), f.binding(for: f.widget)])
        let flow = f.flow(read: { _, _, _, _ in record }, profile: { id, _, _ in
            (try f.profile(id == f.mainProfileID ? f.main : f.widget, expiry: f.time.addingTimeInterval(-30)), true)
        }, identity: { _, _, _, _ in try f.identity(status: .revoked, expired: true) })
        let result = try await flow.inspect(f.expectation(record), context: f.context)
        let details = try XCTUnwrap(result)
        XCTAssertEqual(details.certificate?.expiration.result, .expired)
        XCTAssertEqual(details.certificate?.lifecycleStatus, .revoked)
        XCTAssertEqual(details.certificate?.recordedRevocation.status, .revoked)
        XCTAssertTrue(details.profileDates.allSatisfy(\.retired))
        XCTAssertEqual(details.profileExpiration, .complete(earliest: f.time.addingTimeInterval(-30)))
        XCTAssertEqual(details.record.activity, .active)
    }

    func testObservedVersionAndAbsenceAreSeparateFromRetainedActivityAndVersion() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [], activity: .inactive)
        let lease = try f.lease()
        let liveRow = try InstalledApplicationSnapshot(key: f.key, version: "Private-Observed-Version", build: "7",
                                                       evidence: .init(level: .independentlyObserved))
        for rows in [[liveRow], []] {
            let flow = f.flow(read: { _, _, _, _ in record }, currentLease: { _ in lease }, observe: { query, current in
                XCTAssertEqual(current, lease)
                XCTAssertEqual(query, .installedApplications(try InstalledApplicationsQuery(keys: [f.key])))
                return try f.response(rows)
            })
            let inspected = try await flow.inspect(f.expectation(record), context: f.context, lease: lease)
            let details = try XCTUnwrap(inspected)
            XCTAssertEqual(details.presence, rows.isEmpty ? .absent : .present)
            XCTAssertEqual(details.deviceReadback?.value, .installedApplications(rows))
            XCTAssertEqual(details.record.version, "Private-Recorded-Version")
            XCTAssertEqual(details.record.activity, .inactive)
            f.assertRedacted(details)
        }
    }

    func testUntrackedAndStaleSelectionsReadNoOtherOwnerState() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [], revision: 2)
        let untracked = f.flow(read: { _, _, _, _ in nil }, identity: { _, _, _, _ in XCTFail("Untracked signer read"); return nil })
        let absent = try await untracked.inspect(f.expectation(record), context: f.context)
        XCTAssertNil(absent)
        let stale = f.flow(read: { _, _, _, _ in record }, identity: { _, _, _, _ in XCTFail("Stale signer read"); return nil })
        let old = try f.record(bindings: [])
        await f.expect(.staleGeneration) { _ = try await stale.inspect(f.expectation(old), context: f.context) }
    }

    func testWrongIdentityAndProfileObservationsAreRejected() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [f.binding(for: f.widget)])
        let other = try InstalledDetailsFixture(installation: f.scope.installationID)
        let badSigner = f.flow(read: { _, _, _, _ in record }, identity: { _, _, _, _ in try other.identity() })
        await f.expect(.staleGeneration) { _ = try await badSigner.inspect(f.expectation(record), context: f.context) }
        let badProfiles = try [
            f.profile(f.main),
            f.profile(f.widget, team: other.team),
            f.profile(f.widget, devices: []),
            f.profile(f.widget, trusted: false),
        ]
        for profile in badProfiles {
            let flow = f.flow(read: { _, _, _, _ in record }, profile: { _, _, _ in (profile, false) })
            await f.expect(.integrityFailure) { _ = try await flow.inspect(f.expectation(record), context: f.context) }
        }
    }

    func testOperationRecoveryStateMustBeAttributedToTheExactInstalledScope() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [])
        let unknown = try f.operation(.fullResign, state: .recoveryRequired)
        let flow = f.flow(read: { _, _, _, _ in record }, operation: { _, _, _, _ in unknown })
        let result = try await flow.inspect(f.expectation(record), context: f.context, operationID: unknown.operationID)
        XCTAssertEqual(result?.operation, unknown)
        XCTAssertEqual(result?.operation?.effects.first?.certainty, .unknown)
        let wrongKind = try f.operation(.backup, state: .recoveryRequired)
        let wrong = f.flow(read: { _, _, _, _ in record }, operation: { _, _, _, _ in wrongKind })
        await f.expect(.staleGeneration) {
            _ = try await wrong.inspect(f.expectation(record), context: f.context, operationID: wrongKind.operationID)
        }
        let renewal = try f.operation(.profileRefresh, state: .running)
        let refreshing = f.flow(read: { _, _, _, _ in record }, operation: { _, _, _, _ in renewal })
        let progress = try await refreshing.inspect(f.expectation(record), context: f.context, operationID: renewal.operationID)
        XCTAssertEqual(progress?.operation?.state, .running)
        XCTAssertEqual(progress?.record, record)
    }

    func testRevisionOrGenerationsChangingDuringOwnerReadsFailClosed() async throws {
        let f = try InstalledDetailsFixture()
        let before = try f.record(bindings: [f.binding(for: f.main)])
        let after = try f.record(bindings: before.profileBindings, revision: 2)
        let retained = InstalledDetailsRecordCell(before)
        let revised = f.flow(read: { _, _, _, _ in await retained.value }, profile: { _, _, _ in
            await retained.replace(after)
            return (try f.profile(f.main), false)
        })
        await f.expect(.staleGeneration) { _ = try await revised.inspect(f.expectation(before), context: f.context) }

        let fence = f.fence()
        let next = ContextGenerations(account: f.generations.account, session: f.generations.session,
            team: .init(rawValue: 20), device: f.generations.device)
        let changed = f.flow(fence: fence, read: { _, _, _, _ in before }, profile: { _, _, _ in
            try await fence.replace(next, for: f.scope)
            return (try f.profile(f.main), false)
        })
        await f.expect(.staleGeneration) { _ = try await changed.inspect(f.expectation(before), context: f.context) }
    }

    func testCancellationAndDeadlineDuringOwnerReadPreventDelivery() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [f.binding(for: f.main)])
        let cancelled = f.flow(read: { _, _, _, _ in record }, profile: { _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return (try f.profile(f.main), false)
        })
        await f.expect(.cancelled) {
            _ = try await Task { try await cancelled.inspect(f.expectation(record), context: f.context) }.value
        }
        let timedOut = f.flow(read: { _, _, _, _ in record }, profile: { _, _, _ in
            f.clock.advance(to: f.context.deadline.instant)
            return (try f.profile(f.main), false)
        })
        await f.expect(.deadlineExceeded) { _ = try await timedOut.inspect(f.expectation(record), context: f.context) }
        let noReads = f.flow(read: { _, _, _, _ in XCTFail("Read after cancellation"); return nil })
        await f.expect(.cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await noReads.inspect(f.expectation(record), context: f.context)
            }.value
        }
    }

    func testReadErrorsPreserveLastGoodAndTypedCleanupOrPartialClassification() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [f.binding(for: f.main)])
        for classification in [
            FailureClassification(domain: .persistence, code: .persistenceFailure, phase: .cleaning,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead),
            FailureClassification(domain: .application, code: .partialEffect, phase: .observing,
                retry: .afterReconciliation, effectCertainty: .partial, recoveryAction: .reconcileEffect),
        ] {
            let failed = f.flow(read: { _, _, _, _ in record }, profile: { _, _, _ in
                throw Failure(classification: classification, scope: f.scope, backendCode: 40)
            })
            do {
                _ = try await failed.inspect(f.expectation(record), context: f.context)
                XCTFail("Expected a typed owner failure")
            } catch let failure as Failure {
                XCTAssertEqual(failure.classification, classification)
                f.assertRedacted(failure)
            }
        }
        let lastGood = f.flow(read: { _, _, _, _ in record })
        let inspected = try await lastGood.inspect(f.expectation(record), context: f.context)
        XCTAssertEqual(inspected?.record, record)
    }

    func testLegacyPatchedAppsIsDeviceScopedBookkeepingOnly() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [])
        let deviceScope = try Scope(installationID: f.scope.installationID, deviceID: f.key.deviceID)
        let os = try M11OperatingSystemVersion(major: 17)
        let flow = f.flow(read: { _, _, _, _ in record })
        let markers: [([M11BundleIdentifier]?, Bool?)] = [
            (nil, nil), ([], false), ([try .init(f.main.effectiveBundleID.rawValue)], false),
            ([try .init(f.main.originalBundleID.rawValue)], true)
        ]
        for (patches, projected) in markers {
            let owner = try M11DeviceOwnerState(scope: deviceScope, operatingSystemVersion: os,
                legacySideloadedApps: nil, patchedApps: patches)
            let details = try await flow.inspect(f.expectation(record), context: f.context, legacyState: owner)
            XCTAssertEqual(details?.legacyPatchedAppMarker, projected)
            XCTAssertEqual(details?.record, record)
            XCTAssertEqual(details?.presence, .unknown)
            XCTAssertNil(details?.operation)
        }
        let foreign = try M11DeviceOwnerState(scope: Scope(installationID: f.scope.installationID, deviceID: .init(UUID())),
            operatingSystemVersion: os, legacySideloadedApps: nil, patchedApps: [M11BundleIdentifier(f.main.originalBundleID.rawValue)])
        await f.expect(.staleGeneration) {
            _ = try await flow.inspect(f.expectation(record), context: f.context, legacyState: foreign)
        }
    }

    func testDevicePairingGenerationDoesNotReplaceHistoricalProfileScope() async throws {
        let f = try InstalledDetailsFixture()
        let record = try f.record(bindings: [f.binding(for: f.main)])
        let paired = ContextGenerations(account: f.generations.account, session: f.generations.session, team: f.generations.team,
            device: f.generations.device, pairing: .init(rawValue: 3))
        let context = DeviceRequestContext(operation: f.context.operation, scope: f.scope, generations: paired, deadline: f.context.deadline)
        let flow = f.flow(fence: f.fence(paired), read: { _, _, _, _ in record }, profile: { _, scope, _ in
            XCTAssertEqual(scope, f.teamScope)
            return (try f.profile(f.main), false)
        })
        let result = try await flow.inspect(f.expectation(record), context: context)
        XCTAssertEqual(result?.profileDates.first?.profileID, f.mainProfileID)

        let otherPairing = ContextGenerations(account: paired.account, session: paired.session, team: paired.team,
            device: paired.device, pairing: .init(rawValue: 4))
        let staleScope = try AccountTeamScope(scope: f.scope, generations: otherPairing)
        let staleRecord = try f.record(bindings: [f.binding(for: f.main, assignmentScope: staleScope)])
        let stale = f.flow(fence: f.fence(paired), read: { _, _, _, _ in staleRecord }, profile: { _, _, _ in
            XCTFail("An explicitly bound different pairing must not reach M07")
            return nil
        })
        await f.expect(.staleGeneration) { _ = try await stale.inspect(f.expectation(staleRecord), context: context) }
    }
}

private struct InstalledDetailsFixture: Sendable {
    let team: AccountTeamKey
    let scope: Scope
    let teamScope: AccountTeamScope
    let key: InstalledApplicationKey
    let installedID = InstalledAppID(rawValue: UUID())
    let signer: InstalledSignerReference
    let selection: IdentitySelection
    let main: BundleTarget
    let widget: BundleTarget
    let mainProfileID: ProfileID
    let widgetProfileID: ProfileID
    let mainProfileUUID = UUID()
    let widgetProfileUUID = UUID()
    let device: PortalDeviceIdentifier
    let time = Date(timeIntervalSince1970: 1_798_448_000)
    let clock = InstalledDetailsClock()
    let context: DeviceRequestContext
    let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 2),
        team: .init(rawValue: 3), device: .init(rawValue: 4))

    init(installation: InstallationID = .init(UUID())) throws {
        team = AccountTeamKey(accountID: .init(UUID()), appleTeamID: .init("PRIVATEOPSTEAM"))
        key = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init("example.private.effective"))
        scope = try Scope(installationID: installation, accountID: team.accountID, teamID: team.appleTeamID,
                          deviceID: key.deviceID, appID: .installed(key))
        teamScope = try AccountTeamScope(scope: scope, generations: generations)
        context = DeviceRequestContext(operation: OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()),
            requestID: .init(UUID())), scope: scope, generations: generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 20_000_000_000)))
        let signingKey = SigningIdentityKey(certificateID: .init(digest: try Self.digest(11)), keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: try Self.digest(12)), accountTeam: team)
        signer = InstalledSignerReference(identityID: .init(UUID()), signingKey: signingKey)
        selection = try IdentitySelection(identityID: signer.identityID, signingKey: signingKey, keyOwner: .team(team),
            keyGenerations: .init(account: generations.account, team: generations.team),
            policy: IdentityPolicy(use: .appleService, requiresTrustedIssuer: false,
                                   requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let path = try BundleRelativePath(rawValue: "Payload/PrivateDetails.app")
        let entitlements = try ProvisioningEntitlements(entries: [])
        main = try BundleTarget(path: path, kind: .application, originalBundleID: .init("example.private.original"),
                                effectiveBundleID: key.effectiveBundleID, entitlements: entitlements)
        widget = try BundleTarget(path: .init(rawValue: path.rawValue + "/PlugIns/PrivateDetails.appex"),
            kind: .appExtension, parentPath: path, originalBundleID: .init("example.private.original.widget"),
            effectiveBundleID: .init("example.private.effective.widget"), entitlements: entitlements)
        device = try PortalDeviceIdentifier(rawValue: "Private-Details-Portal-Device")
        mainProfileID = try Self.profileID(for: main)
        widgetProfileID = try Self.profileID(for: widget)
    }

    static func digest(_ byte: UInt8) throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: Data(repeating: byte, count: 32))
    }

    func binding(for target: BundleTarget, assignmentScope: AccountTeamScope? = nil,
                 certificate: CertificateID? = nil, profileID: ProfileID? = nil, assignmentRevision: UInt64 = 1,
                 profileUUID: UUID? = nil) throws -> InstalledProfileBinding {
        try InstalledProfileBinding(scope: assignmentScope ?? teamScope, application: key, device: device, target: target,
            profileID: profileID ?? (target.kind == .application ? mainProfileID : widgetProfileID),
            profileUUID: profileUUID ?? (target.kind == .application ? mainProfileUUID : widgetProfileUUID),
            identity: selection, certificateID: certificate ?? signer.signingKey.certificateID,
            revision: .init(rawValue: assignmentRevision))
    }

    func record(bindings: [InstalledProfileBinding], revision: UInt64 = 1,
                activity: InstalledApplicationActivity = .active, widgetVersion: String? = "Private-Widget-Version",
                extensionProfile: ProfileID? = nil) throws -> InstalledApplicationRecord {
        try InstalledApplicationRecord(installedApplicationID: installedID, key: key, revision: .init(rawValue: revision),
            scope: scope, mainBundlePath: main.path, originalMainBundleID: main.originalBundleID,
            extensions: [InstalledExtensionRecord(path: widget.path, parentPath: main.path,
                originalBundleID: widget.originalBundleID, effectiveBundleID: widget.effectiveBundleID,
                profileID: extensionProfile ?? widgetProfileID, version: widgetVersion)], signer: signer, profileBindings: bindings,
            version: "Private-Recorded-Version", build: "Private-Recorded-Build", installedAt: time,
            expiresAt: time.addingTimeInterval(30_000), activity: activity, evidence: .init(level: .independentlyObserved))
    }
}

private extension InstalledDetailsFixture {
    func fence(_ current: ContextGenerations? = nil) -> ConfigurationGenerationFenceCoordinator {
        ConfigurationGenerationFenceCoordinator(initial: [scope: current ?? generations], clock: clock)
    }

    func expectation(_ record: InstalledApplicationRecord) -> InstalledApplicationRevisionBinding {
        .init(installedApplicationID: record.installedApplicationID, key: record.key, revision: record.revision)
    }

    func flow(
        fence: ConfigurationGenerationFenceCoordinator? = nil,
        read: @escaping InstalledAppDetection.ReadRecord,
        profile: @escaping InstalledDetailsAndExpiration.ReadProfile = { _, _, _ in nil },
        identity: @escaping InstalledDetailsAndExpiration.ReadIdentity = { _, _, _, _ in nil },
        operation: @escaping InstalledDetailsAndExpiration.ReadOperation = { _, _, _, _ in
            XCTFail("Unexpected operation read")
            throw CocoaError(.fileReadUnknown)
        },
        currentLease: @escaping InstalledAppDetection.CurrentLease = { _ in
            XCTFail("Unexpected device lease")
            throw CocoaError(.fileReadUnknown)
        },
        observe: @escaping InstalledAppDetection.Observe = { _, _ in
            XCTFail("Unexpected device query")
            throw CocoaError(.fileReadUnknown)
        }
    ) -> InstalledDetailsAndExpiration {
        let detection = InstalledAppDetection(clock: clock, readRecord: read, currentLease: currentLease, observe: observe)
        return InstalledDetailsAndExpiration(detection: detection, generations: fence ?? self.fence(), clock: clock,
            readProfile: profile, readIdentity: identity, readOperation: operation, wallNow: { time })
    }

    static func bytes(for target: BundleTarget) -> Data { Data(("fixture-profile:" + target.path.rawValue).utf8) }

    static func profileID(for target: BundleTarget) throws -> ProfileID {
        try ProfileID(digest: .init(bytes: Data(CryptoKit.SHA256.hash(data: bytes(for: target)))))
    }

    func profile(_ target: BundleTarget, team: AccountTeamKey? = nil, devices: [PortalDeviceIdentifier]? = nil,
                 expiry: Date? = nil, trusted: Bool = true) throws -> ProvisioningProfile {
        let binding = try binding(for: target)
        return try ProvisioningProfile(profileID: binding.profileID, profileUUID: binding.profileUUID,
            accountTeam: team ?? self.team, bundlePattern: .exact(target.effectiveBundleID),
            createdAt: time.addingTimeInterval(-120),
            expiresAt: expiry ?? time.addingTimeInterval(target.kind == .application ? 7_200 : 1_800),
            certificateIDs: [binding.certificateID], deviceIdentifiers: devices ?? [device], appGroups: [],
            capabilities: [], entitlements: target.entitlements, signatureTrust: trusted ? .cryptographicallyVerified : .unverified,
            trustEvidence: trusted ? .init(profileID: binding.profileID, evidenceLevel: .cryptographicallyVerified,
                                           verifiedAt: time) : nil)
    }

    func identity(status: IdentityLifecycleStatus = .active, expired: Bool = false) throws -> IdentityReport {
        let identityScope = try Scope(installationID: scope.installationID, accountID: team.accountID, teamID: team.appleTeamID)
        let revocation = try CertificateRevocationEvidence(status: status == .revoked ? .revoked : .unknown,
            evidenceLevel: status == .revoked ? .cryptographicallyVerified : nil, observedAt: status == .revoked ? time : nil)
        let certificate = try CertificateMetadata(certificateID: signer.signingKey.certificateID,
            publicKeyFingerprint: signer.signingKey.publicKeyFingerprint, subject: nil, issuer: nil, teamClaim: team,
            remoteCertificateID: nil, validity: .init(notBefore: time.addingTimeInterval(-3_600),
                                                       notAfter: time.addingTimeInterval(expired ? -1 : 7_200)),
            issuerTrust: .trusted, revocation: revocation)
        return try IdentityReport(identityID: signer.identityID, signingKey: signer.signingKey, keyOwner: .team(team),
            scope: identityScope, generations: .init(account: generations.account, team: generations.team), revision: .init(rawValue: 1),
            lifecycleStatus: status, keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: .init(status: .present, profileIDs: [mainProfileID, widgetProfileID]), observedAt: time)
    }

    func lease() throws -> DeviceLease {
        let service = DeviceServiceID("com.apple.mobile.installation_proxy")
        let capabilityKey = try CapabilityKey(backend: .init(identifier: "fixture", revision: "synthetic-details"),
            artifactDigest: Self.digest(15), osBuild: "fixture-os", deviceFamily: "fixture-device", protocolKind: .lockdown,
            route: .usb, service: service, featureVariant: "readback")
        let request = try CapabilityRequest(target: key.deviceID, capability: .installedAppQuery, key: capabilityKey, context: context)
        let capability = try CapabilitySnapshot(target: key.deviceID, capability: .installedAppQuery, key: capabilityKey,
            status: .qualified(.init(rawValue: UUID())), generations: generations, observedAt: clock.now(), expiresAt: context.deadline.instant)
        return try DeviceLease(id: UUID(), request: request, capability: capability,
            serviceGeneration: .init(serviceID: service, generation: .init(rawValue: 1)),
            expiresAt: context.deadline.instant, now: clock.now())
    }

    func response(_ apps: [InstalledApplicationSnapshot]) throws -> DeviceObservation {
        let subjects: [EvidenceSubjectID] = [.device(key.deviceID)] + apps.map { .installedApplication($0.key) }
        let readback = try DeviceQueryObservation(id: .init(UUID()), operation: context.operation, scope: scope,
            generations: generations, observedAt: clock.now(), subjectIDs: subjects, value: .installedApplications(apps),
            evidence: .init(level: .independentlyObserved))
        return try DeviceObservation(result: .query(readback), observedSubjects: subjects, backendCode: nil, evidence: .readBackVerified)
    }

    func initialOperation(_ kind: OperationKind) throws -> OperationSnapshot {
        let frozen = try FrozenContext(operationID: .init(UUID()), scope: scope, configurationRevision: .init(rawValue: 1),
            generations: generations, deadline: .init(instant: time.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: kind, context: frozen, requestID: .init(UUID()),
            version: .init(revision: 1, digest: Self.digest(16)), deadline: context.deadline)
        return try OperationSnapshot(plan: plan, attemptID: .init(UUID()))
    }

    func operation(_ kind: OperationKind, state: OperationState) throws -> OperationSnapshot {
        var snapshot = try initialOperation(kind)
        func advance(_ payload: OperationEventPayload) throws {
            snapshot = try OperationReducer().reduce(snapshot, event(snapshot, payload))
        }
        try advance(queued(snapshot))
        try advance(running())
        if state == .recoveryRequired {
            let effect = intent(snapshot)
            try advance(.effectIntended(effect, at: clock.now()))
            try advance(.effectSubmitted(effectID: effect.effectID, attemptID: snapshot.attemptID, at: clock.now()))
            try advance(.transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)))
        }
        XCTAssertEqual(snapshot.state, state)
        return snapshot
    }

    func event(_ before: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
        OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision, payload: payload)
    }

    func queued(_ before: OperationSnapshot) -> OperationEventPayload {
        .transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: before.plan.requestID, version: before.plan.version, disposition: .accepted, at: clock.now())))
    }

    func running() -> OperationEventPayload {
        .transition(to: .running, evidence: .readiness(.init(dependencies: .satisfied, conflictLock: .satisfied,
            preconditions: .satisfied, currentGenerations: generations, at: clock.now())))
    }

    func intent(_ snapshot: OperationSnapshot, observedProfile: ProfileID? = nil) -> OperationEffectIntent {
        let kind: OperationEffectKind
        switch snapshot.plan.kind {
        case .backup: kind = .backupTransfer
        case .profileRefresh: kind = .profileMutation
        default: kind = .deviceInstall
        }
        let subjects: [EvidenceSubjectID] = [.installedApplication(key)] + (observedProfile.map { [.profile($0)] } ?? [])
        return OperationEffectIntent(operationID: snapshot.operationID, effectID: .init(UUID()), attemptID: snapshot.attemptID,
            planVersion: snapshot.plan.version, kind: kind,
            scope: scope, generations: generations, subjectIDs: subjects,
            desiredDigest: snapshot.plan.version.digest, deadline: context.deadline, requiresObservation: true)
    }

    func commitInstall(_ record: InstalledApplicationRecord, owner: AppManagementRepository,
                       kind: OperationKind = .install, previous: InstalledApplicationRecord? = nil,
                       observedProfile: ProfileID? = nil) async throws -> OperationSnapshot {
        var snapshot = try initialOperation(kind)
        _ = try await owner.persist(.admit(plan: snapshot.plan, initialSnapshot: snapshot),
                                    recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let metadata = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
        func advance(_ payload: OperationEventPayload) async throws {
            let change = event(snapshot, payload)
            let next = try OperationReducer().reduce(snapshot, change)
            _ = try await owner.persist(.transition(before: snapshot, event: change, committedSnapshot: next), recovery: metadata)
            snapshot = next
        }
        try await advance(queued(snapshot))
        try await advance(running())
        let effect = intent(snapshot, observedProfile: observedProfile)
        try await advance(.effectIntended(effect, at: clock.now()))
        try await advance(.effectSubmitted(effectID: effect.effectID, attemptID: snapshot.attemptID, at: clock.now()))
        let readback = Observation(id: .init(UUID()), operationID: snapshot.operationID, effectID: effect.effectID,
            scope: scope, generations: generations, subjectIDs: effect.subjectIDs, observedAt: time,
            evidence: .init(level: .independentlyObserved, expectedDigest: effect.desiredDigest, actualDigest: effect.desiredDigest))
        try await advance(.effectObserved(readback, attemptID: snapshot.attemptID))
        let proof = OperationCommitReceipt(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
            planVersion: snapshot.plan.version, observedEffectIDs: [effect.effectID], outcomeDigest: snapshot.plan.version.digest, committedAt: time)
        let terminalEvent = event(snapshot, .transition(to: .succeeded, evidence: .committed(proof, at: clock.now())))
        let committed = try OperationReducer().reduce(snapshot, terminalEvent)
        let envelope = try CommittedOperationEvent(before: snapshot, event: terminalEvent, committedSnapshot: committed)
        let installed = try AppInstalledStateSnapshot(operationID: snapshot.operationID, scope: scope, generations: generations,
            key: key, presence: .present, currentRecord: record, lastKnownGoodRecord: previous, observedAt: time,
            evidence: .init(level: .independentlyObserved))
        _ = try await owner.commitOutcome(envelope, installedState: installed, holds: [], recovery: metadata)
        return committed
    }

    func openStore(_ storage: ArtifactRepositoryFixture, _ schema: StoreSchema) async throws -> PrivateStore {
        let store = PrivateStore(rootURL: storage.root, installationID: storage.installation, clock: clock, journalWallTime: { time })
        guard case .ready = try await store.open(schema) else { throw CocoaError(.fileReadCorruptFile) }
        return store
    }

    func saveProfile(_ target: BundleTarget, in owner: ProvisioningRepository, store: PrivateStore,
                     files: ProtectedFileStore, root: UUID, bytes: [UUID: Data]) async throws {
        let id = try XCTUnwrap(bytes.first { $0.value == Self.bytes(for: target) }?.key)
        let profile = try self.profile(target)
        let op = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: profile.profileID.digest), kind: .init("profile")),
            byteCount: UInt64(Self.bytes(for: target).count), storageReferenceID: id)
        let permit = try FileScope(rootID: root, owner: .provisioning, operation: op, scope: scope, generations: generations,
            allowedActions: [.write, .rename], deadline: context.deadline)
        let stage = try ProtectedFileStage(id: id, source: .artifact(artifact), operation: op, scope: scope, generations: generations,
            digest: profile.profileID.digest, byteCount: artifact.byteCount, deadline: context.deadline)
        let staged = try await files.files(.stage(stage), authorization: permit)
        guard case .staged(let file) = staged.outcome else { throw CocoaError(.fileWriteUnknown) }
        let receipt = try await files.files(.promote(file, expectedRevision: file.revision), authorization: permit)
        guard case .promoted(let retained) = receipt.outcome else { throw CocoaError(.fileWriteUnknown) }
        let input = try ProfileInput(referenceID: id, expectedDigest: profile.profileID, scope: teamScope, operation: op,
                                     deadline: context.deadline)
        let candidate = try ProfileCandidate(input: input, target: target, profile: profile, at: clock.now())
        let revision = try await store.revision(for: scope, generations: generations)
        _ = try await owner.retain(candidate, file: retained, batchID: UUID(), expected: revision, deadline: context.deadline)
    }

    func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            assertRedacted(failure, file: file, line: line)
        } catch {
            XCTFail("Expected typed failure, got \(error)", file: file, line: line)
        }
    }

    func assertRedacted(_ value: Any, file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for sentinel in [team.appleTeamID.rawValue, scope.installationID.rawValue.uuidString, key.effectiveBundleID.rawValue,
                             "Private-Recorded-Version", "Private-Observed-Version", "Private-Widget-Version", device.rawValue] {
                XCTAssertFalse(text.contains(sentinel), file: file, line: line)
            }
        }
    }
}

private struct InstalledProfileBytes: ProtectedFileSourceAccess {
    let bytes: [UUID: Data]

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source, let payload = bytes[artifact.storageReferenceID] else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try payload.withUnsafeBytes(body)
    }
}

private final class InstalledDetailsClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance(to next: MonotonicInstant) { lock.withLock { instant = next } }
}

private actor InstalledDetailsRecordCell {
    private(set) var value: InstalledApplicationRecord
    init(_ initial: InstalledApplicationRecord) { value = initial }
    func replace(_ replacement: InstalledApplicationRecord) { value = replacement }
}
