import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTAPP0002Tests: XCTestCase {
    func testInternalAndDigestIdentifiersRemainDistinctTypes() throws {
        let uuid = Self.uuid(1)
        let accountID = AccountID(rawValue: uuid)
        let deviceID = DeviceID(rawValue: uuid)

        XCTAssertEqual(accountID.rawValue, deviceID.rawValue)
        XCTAssertNotEqual(String(reflecting: type(of: accountID)), String(reflecting: type(of: deviceID)))

        let sharedDigest = try Self.digest(0xA5)
        let certificateID = CertificateID(digest: sharedDigest)
        let profileID = ProfileID(digest: sharedDigest)
        XCTAssertEqual(certificateID.digest, profileID.digest)
        XCTAssertNotEqual(String(reflecting: type(of: certificateID)), String(reflecting: type(of: profileID)))
    }

    func testCompoundRecordIdentitiesPreserveTheirTypedComponents() throws {
        let digest = try Self.digest(0x5C)
        let accountID = AccountID(rawValue: Self.uuid(25))
        let team = AccountTeamKey(accountID: accountID, appleTeamID: AppleTeamID("TEAM000001"))
        let scope = try Scope(installationID: InstallationID(rawValue: Self.uuid(26)), accountID: accountID)

        let pairing = PairingRecordIdentity(
            recordID: PairingRecordID(rawValue: Self.uuid(27)),
            contentDigest: PairingRecordContentDigest(digest: digest)
        )
        let signingArtifact = SigningArtifactID(
            recordID: SigningArtifactRecordID(rawValue: Self.uuid(28)),
            contentDigest: SigningArtifactContentDigest(digest: digest)
        )
        let backup = BackupID(
            recordID: BackupRecordID(rawValue: Self.uuid(29)),
            manifestDigest: BackupManifestDigest(digest: digest)
        )
        let download = DownloadIdentity(
            downloadID: DownloadID(rawValue: Self.uuid(30)),
            requestFingerprint: DownloadRequestFingerprint(digest: digest)
        )
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(31)),
            attemptID: AttemptID(rawValue: Self.uuid(32)),
            parentOperationID: OperationID(rawValue: Self.uuid(33)),
            requestID: RequestID(rawValue: Self.uuid(34))
        )
        let snapshot = ConfigSnapshotID(scope: scope, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 4))
        let projection = WidgetProjectionIdentity(revision: ProjectionRevision(rawValue: 7), schemaVersion: 2)

        XCTAssertEqual(pairing.contentDigest.digest, digest)
        XCTAssertEqual(signingArtifact.contentDigest.digest, digest)
        XCTAssertEqual(backup.manifestDigest.digest, digest)
        XCTAssertEqual(download.requestFingerprint.digest, digest)
        XCTAssertEqual(operation.parentOperationID?.rawValue, Self.uuid(33))
        XCTAssertEqual(operation.requestID?.rawValue, Self.uuid(34))
        XCTAssertEqual(snapshot.scope.accountID, team.accountID)
        XCTAssertEqual(projection.revision.rawValue, 7)
        XCTAssertEqual(try JSONDecoder().decode(ConfigSnapshotID.self, from: JSONEncoder().encode(snapshot)), snapshot)
        XCTAssertEqual(try JSONDecoder().decode(WidgetProjectionIdentity.self, from: JSONEncoder().encode(projection)), projection)
    }

    func testExternalValuesAreScopedByDeviceSourceAndAccount() throws {
        let bundle = EffectiveBundleID("com.example.shared")
        let firstDevice = DeviceID(rawValue: Self.uuid(2))
        let secondDevice = DeviceID(rawValue: Self.uuid(3))
        let firstInstalledKey = InstalledApplicationKey(deviceID: firstDevice, effectiveBundleID: bundle)
        let secondInstalledKey = InstalledApplicationKey(deviceID: secondDevice, effectiveBundleID: bundle)
        XCTAssertNotEqual(firstInstalledKey, secondInstalledKey)

        let originalBundle = OriginalBundleID("com.example.shared")
        let firstSource = SourceID(rawValue: Self.uuid(4))
        let secondSource = SourceID(rawValue: Self.uuid(5))
        let firstSourceKey = SourceApplicationKey(sourceID: firstSource, originalBundleID: originalBundle)
        let secondSourceKey = SourceApplicationKey(sourceID: secondSource, originalBundleID: originalBundle)
        XCTAssertNotEqual(firstSourceKey, secondSourceKey)

        let descriptor = ArtifactDescriptorDigest(digest: try Self.digest(0x6A))
        func releaseKey(for app: SourceApplicationKey) -> SourceReleaseKey {
            SourceReleaseKey(
                sourceApplication: app,
                trackID: ReleaseTrackID("stable"),
                version: ReleaseVersion("1.2.3"),
                build: nil,
                platform: ReleasePlatformID("iOS"),
                artifactDescriptorDigest: descriptor
            )
        }
        XCTAssertNotEqual(releaseKey(for: firstSourceKey), releaseKey(for: secondSourceKey))

        let teamID = AppleTeamID("TEAM000001")
        let firstAccountTeam = AccountTeamKey(accountID: AccountID(rawValue: Self.uuid(6)), appleTeamID: teamID)
        let secondAccountTeam = AccountTeamKey(accountID: AccountID(rawValue: Self.uuid(7)), appleTeamID: teamID)
        XCTAssertNotEqual(firstAccountTeam, secondAccountTeam)
        XCTAssertNotEqual(
            PortalApplicationKey(accountTeam: firstAccountTeam, resourceID: AppleResourceID("resource-1")),
            PortalApplicationKey(accountTeam: secondAccountTeam, resourceID: AppleResourceID("resource-1"))
        )
    }

    func testScopeRejectsUnpairedOrMismatchedIdentityReferences() throws {
        let installationID = InstallationID(rawValue: Self.uuid(8))
        let teamID = AppleTeamID("TEAM000001")
        XCTAssertThrowsError(try Scope(installationID: installationID, teamID: teamID)) {
            XCTAssertEqual($0 as? ScopeError, .teamRequiresAccount)
        }

        let firstDevice = DeviceID(rawValue: Self.uuid(9))
        let secondDevice = DeviceID(rawValue: Self.uuid(10))
        let installedKey = InstalledApplicationKey(
            deviceID: firstDevice,
            effectiveBundleID: EffectiveBundleID("com.example.app")
        )
        XCTAssertThrowsError(
            try Scope(
                installationID: installationID,
                deviceID: secondDevice,
                appID: .installed(installedKey)
            )
        ) {
            XCTAssertEqual($0 as? ScopeError, .installedApplicationRequiresMatchingDevice)
        }

        let accountID = AccountID(rawValue: Self.uuid(11))
        let sourceID = SourceID(rawValue: Self.uuid(12))
        let catalogKey = SourceApplicationKey(
            sourceID: sourceID,
            originalBundleID: OriginalBundleID("com.example.catalog")
        )
        XCTAssertThrowsError(
            try Scope(
                installationID: installationID,
                appID: .catalog(catalogKey),
                sourceID: SourceID(rawValue: Self.uuid(13))
            )
        ) {
            XCTAssertEqual($0 as? ScopeError, .catalogApplicationRequiresMatchingSource)
        }

        let portalKey = PortalApplicationKey(
            accountTeam: AccountTeamKey(accountID: accountID, appleTeamID: teamID),
            resourceID: AppleResourceID("resource-1")
        )
        XCTAssertThrowsError(
            try Scope(installationID: installationID, accountID: accountID, appID: .portal(portalKey))
        ) {
            XCTAssertEqual($0 as? ScopeError, .portalApplicationRequiresMatchingAccountAndTeam)
        }

        let allowedAccountScope = try Scope(installationID: installationID, accountID: accountID)
        XCTAssertEqual(allowedAccountScope.accountID, accountID)
        XCTAssertNil(allowedAccountScope.teamID)
    }

    func testScopeDecodingRechecksTeamPairingInvariant() throws {
        let malformed = Data(
            #"{"installationID":{"rawValue":"00000000-0000-0000-0000-000000000001"},"accountID":null,"teamID":{"rawValue":"TEAM000001"},"deviceID":null,"appID":null,"sourceID":null}"#.utf8
        )
        XCTAssertThrowsError(try JSONDecoder().decode(Scope.self, from: malformed))
    }

    func testFrozenContextBindsGenerationsDeadlineAndPlanDigests() throws {
        let accountID = AccountID(rawValue: Self.uuid(14))
        let deviceID = DeviceID(rawValue: Self.uuid(15))
        let teamID = AppleTeamID("TEAM000001")
        let scope = try Scope(
            installationID: InstallationID(rawValue: Self.uuid(16)),
            accountID: accountID,
            teamID: teamID,
            deviceID: deviceID
        )
        let generations = ContextGenerations(
            account: AccountGeneration(rawValue: 2),
            session: SessionGeneration(rawValue: 3),
            team: TeamGeneration(rawValue: 4),
            device: DeviceGeneration(rawValue: 5),
            pairing: PairingGeneration(rawValue: 6)
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(17)),
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 8),
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(60)),
            interactionPolicy: .foreground,
            planDigests: OperationPlanDigests(
                artifact: ArtifactPlanDigest(digest: try Self.digest(0x11)),
                profile: ProfilePlanDigest(digest: try Self.digest(0x22)),
                identity: IdentityPlanDigest(digest: try Self.digest(0x33))
            )
        )

        XCTAssertTrue(context.hasCurrentGenerations(generations))
        XCTAssertFalse(context.isExpired(at: now))
        XCTAssertTrue(context.isExpired(at: now.addingTimeInterval(60)))

        let stale = ContextGenerations(
            account: generations.account,
            session: generations.session,
            team: generations.team,
            device: generations.device,
            pairing: PairingGeneration(rawValue: 7)
        )
        XCTAssertFalse(context.hasCurrentGenerations(stale))
        XCTAssertThrowsError(
            try FrozenContext(
                operationID: OperationID(rawValue: Self.uuid(18)),
                scope: try Scope(installationID: InstallationID(rawValue: Self.uuid(19))),
                configurationRevision: ConfigurationRevision(rawValue: 1),
                generations: ContextGenerations(device: DeviceGeneration(rawValue: 1)),
                deadline: OperationDeadline(instant: now),
                interactionPolicy: .backgroundReadOnly
            )
        ) {
            XCTAssertEqual($0 as? FrozenContextError, .deviceGenerationRequiresDevice)
        }
        XCTAssertThrowsError(try DeviceGeneration(rawValue: .max).successor()) {
            XCTAssertEqual($0 as? GenerationError, .exhausted)
        }

        let encoded = try JSONEncoder().encode(context)
        XCTAssertEqual(try JSONDecoder().decode(FrozenContext.self, from: encoded), context)

        var invalidPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var invalidScope = try XCTUnwrap(invalidPayload["scope"] as? [String: Any])
        invalidScope["deviceID"] = NSNull()
        invalidPayload["scope"] = invalidScope
        let invalidEncoding = try JSONSerialization.data(withJSONObject: invalidPayload)
        XCTAssertThrowsError(try JSONDecoder().decode(FrozenContext.self, from: invalidEncoding))
    }

    func testDigestValidationAndTypedDigestRoundTrip() throws {
        let digest = try SHA256Digest(hex: String(repeating: "ab", count: 32))
        XCTAssertEqual(digest.hex, String(repeating: "ab", count: 32))
        XCTAssertThrowsError(try SHA256Digest(bytes: Data(repeating: 0, count: 31)))
        XCTAssertThrowsError(try SHA256Digest(hex: "not-a-sha256"))

        let certificateID = CertificateID(digest: digest)
        let profileID = ProfileID(digest: digest)
        let artifactID = ArtifactID(
            digest: ArtifactContentDigest(digest: digest),
            kind: ArtifactKindID("ipa")
        )
        let certificateData = try JSONEncoder().encode(certificateID)
        let profileData = try JSONEncoder().encode(profileID)
        XCTAssertEqual(try JSONDecoder().decode(CertificateID.self, from: certificateData), certificateID)
        XCTAssertEqual(try JSONDecoder().decode(ProfileID.self, from: profileData), profileID)
        XCTAssertEqual(artifactID.digest.digest, digest)
    }

    func testEvidenceSerializationContainsOnlyRedactedReferences() throws {
        let operationID = OperationID(rawValue: Self.uuid(20))
        let effectID = EffectID(rawValue: Self.uuid(21))
        let deviceID = DeviceID(rawValue: Self.uuid(22))
        let scope = try Scope(
            installationID: InstallationID(rawValue: Self.uuid(23)),
            deviceID: deviceID
        )
        let generations = ContextGenerations(device: DeviceGeneration(rawValue: 4))
        let serviceGeneration = ServiceGenerationReference(
            serviceID: DeviceServiceID("device.lockdown"),
            generation: ServiceGeneration(rawValue: 9)
        )
        let evidence = RedactedEvidence(
            level: .independentlyObserved,
            expectedDigest: try Self.digest(0x44),
            actualDigest: try Self.digest(0x44),
            backendCode: 0
        )
        let observation = Observation(
            id: ObservationID(rawValue: Self.uuid(24)),
            operationID: operationID,
            effectID: effectID,
            scope: scope,
            generations: generations,
            serviceGeneration: serviceGeneration,
            subjectIDs: [.device(deviceID)],
            observedAt: Date(timeIntervalSince1970: 1_800_000_100),
            evidence: evidence
        )
        let receipt = EffectReceipt(
            operationID: operationID,
            effectID: effectID,
            scope: scope,
            generations: generations,
            serviceGeneration: serviceGeneration,
            subjectIDs: [.device(deviceID)],
            recordedAt: Date(timeIntervalSince1970: 1_800_000_101),
            certainty: .confirmed,
            evidence: evidence
        )

        let encoder = JSONEncoder()
        let encodedContext = try encoder.encode(
            FrozenContext(
                operationID: operationID,
                scope: scope,
                configurationRevision: ConfigurationRevision(rawValue: 2),
                generations: generations,
                deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_800_000_200)),
                interactionPolicy: .backgroundReadOnly
            )
        )
        let encodedObservation = try encoder.encode(observation)
        let encodedReceipt = try encoder.encode(receipt)
        let serialized = [encodedContext, encodedObservation, encodedReceipt]
            .compactMap { String(data: $0, encoding: .utf8) }
            .joined(separator: "\n")

        XCTAssertFalse(serialized.contains("credential-secret-sentinel"))
        XCTAssertFalse(serialized.contains("private-key-sentinel"))
        XCTAssertFalse(serialized.contains("pairing-payload-sentinel"))
        XCTAssertTrue(serialized.contains(evidence.expectedDigest?.hex ?? ""))
        XCTAssertEqual(try JSONDecoder().decode(Observation.self, from: encodedObservation), observation)
        XCTAssertEqual(try JSONDecoder().decode(EffectReceipt.self, from: encodedReceipt), receipt)
    }

    private static func digest(_ byte: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: byte, count: 32))
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }
}
