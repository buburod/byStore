import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTPST0001ReconstructionTests: XCTestCase {
    func testSigningArtifactRestorationPreservesAllPublicFieldsAndRejectsWrongManifest() throws {
        let source = try artifact(byte: 0x31, kind: "source")
        let inputManifest = ManifestID(digest: digest(0x32))
        let outputManifest = ManifestID(digest: digest(0x39))
        let signed = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest(0x33)),
                kind: ArtifactKindID(rawValue: "signed-ipa")
            ),
            byteCount: 256,
            manifestID: outputManifest,
            storageReferenceID: uuid(34)
        )
        let operation = operationIdentity()
        let profileBinding = SigningProfileBinding(
            targetPath: try BundleRelativePath(rawValue: "Payload/Example.app"),
            profileID: ProfileID(digest: digest(0x35))
        )
        let policy = try VerificationPolicy(revision: 1)
        let findings = try policy.requiredDimensions.map {
            try VerificationFinding(dimension: $0, status: .passed,
                evidence: RedactedEvidence(level: .cryptographicallyVerified))
        }
        let verification = try VerificationReport(artifact: signed, policy: policy, findings: findings)
        let value = try SigningArtifact(restoring:
            SigningArtifactID(
                recordID: SigningArtifactRecordID(rawValue: uuid(36)),
                contentDigest: SigningArtifactContentDigest(digest: digest(0x33))
            ),
            artifact: signed,
            operation: operation,
            parentArtifactID: source.id,
            inputManifestID: inputManifest,
            certificateID: CertificateID(digest: digest(0x37)),
            profileBindings: [profileBinding],
            signingPlanDigest: ArtifactPlanDigest(digest: digest(0x38)),
            verificationReport: verification
        )

        XCTAssertEqual(value.artifact, signed)
        XCTAssertEqual(value.operation, operation)
        XCTAssertEqual(value.parentArtifactID, source.id)
        XCTAssertEqual(value.inputManifestID, inputManifest)
        XCTAssertEqual(value.profileBindings, [profileBinding])
        XCTAssertTrue(value.isLocallyVerified)

        let wrongOutput = try ArtifactRef(id: signed.id, byteCount: signed.byteCount,
                                          manifestID: inputManifest, storageReferenceID: signed.storageReferenceID)

        XCTAssertThrowsError(try SigningArtifact(restoring:
            value.id,
            artifact: wrongOutput,
            operation: operation,
            parentArtifactID: source.id,
            inputManifestID: inputManifest,
            certificateID: value.certificateID,
            profileBindings: value.profileBindings,
            signingPlanDigest: value.signingPlanDigest,
            verificationReport: verification
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testBackupManifestRestorationPreservesCompleteProjectionAndRejectsInconsistentTotals() throws {
        let valid = try backupManifest(totalBytes: 0)
        let reconstructed = try BackupManifest(
            restoring: valid.id,
            operation: valid.operation,
            scope: valid.scope,
            generations: valid.generations,
            installedApplicationID: valid.installedApplicationID,
            installedKey: valid.installedKey,
            installedRevision: valid.installedRevision,
            originalBundleID: valid.originalBundleID,
            effectiveBundleID: valid.effectiveBundleID,
            capturedVersion: valid.capturedVersion,
            capturedBuild: valid.capturedBuild,
            sourceReleaseID: valid.sourceReleaseID,
            deviceID: valid.deviceID,
            accountID: valid.accountID,
            teamID: valid.teamID,
            helper: valid.helper,
            helperNonce: valid.helperNonce,
            transferRootID: valid.transferRootID,
            capturedAt: valid.capturedAt,
            operatingSystemVersion: valid.operatingSystemVersion,
            profileMappingRevision: valid.profileMappingRevision,
            groupMappingRevision: valid.groupMappingRevision,
            originalPayload: valid.originalPayload,
            originalSigner: valid.originalSigner,
            appGroups: valid.appGroups,
            expectedRoots: valid.expectedRoots,
            capturedRoots: valid.capturedRoots,
            exclusions: valid.exclusions,
            skippedEntries: valid.skippedEntries,
            entries: valid.entries,
            totalBytes: valid.totalBytes,
            completeness: valid.completeness,
            manifestReceipt: valid.manifestReceipt,
            integrityEvidence: valid.integrityEvidence
        )
        XCTAssertEqual(reconstructed, valid)

        XCTAssertThrowsError(try BackupManifest(
            restoring: valid.id,
            operation: valid.operation,
            scope: valid.scope,
            generations: valid.generations,
            installedApplicationID: valid.installedApplicationID,
            installedKey: valid.installedKey,
            installedRevision: valid.installedRevision,
            originalBundleID: valid.originalBundleID,
            effectiveBundleID: valid.effectiveBundleID,
            capturedVersion: valid.capturedVersion,
            capturedBuild: valid.capturedBuild,
            sourceReleaseID: valid.sourceReleaseID,
            deviceID: valid.deviceID,
            accountID: valid.accountID,
            teamID: valid.teamID,
            helper: valid.helper,
            helperNonce: valid.helperNonce,
            transferRootID: valid.transferRootID,
            capturedAt: valid.capturedAt,
            operatingSystemVersion: valid.operatingSystemVersion,
            profileMappingRevision: valid.profileMappingRevision,
            groupMappingRevision: valid.groupMappingRevision,
            originalPayload: valid.originalPayload,
            originalSigner: valid.originalSigner,
            appGroups: valid.appGroups,
            expectedRoots: valid.expectedRoots,
            capturedRoots: valid.capturedRoots,
            exclusions: valid.exclusions,
            skippedEntries: valid.skippedEntries,
            entries: valid.entries,
            totalBytes: 1,
            completeness: valid.completeness,
            manifestReceipt: valid.manifestReceipt,
            integrityEvidence: valid.integrityEvidence
        ))
    }

    func testOperationSnapshotRestorationRetainsExactStateAndRejectsForgedTerminalProjection() throws {
        let identity = operationIdentity()
        let context = try FrozenContext(
            operationID: identity.operationID,
            scope: scope(),
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1), device: DeviceGeneration(rawValue: 2)),
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 500)),
            interactionPolicy: .foreground
        )
        let plan = try OperationPlan(
            kind: .install,
            context: context,
            requestID: identity.requestID!,
            version: OperationPlanVersion(revision: 1, digest: digest(0x41)),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
        )
        let snapshot = try OperationSnapshot(plan: plan, attemptID: identity.attemptID)
        let restored = try OperationSnapshot(
            restoring: snapshot.plan,
            attemptID: snapshot.attemptID,
            revision: snapshot.revision,
            state: snapshot.state,
            phase: snapshot.phase,
            progress: snapshot.progress,
            effects: snapshot.effects,
            cancellationRequested: snapshot.cancellationRequested,
            failure: snapshot.failure,
            completion: snapshot.completion,
            waitingPrerequisite: snapshot.waitingPrerequisite,
            recoveryReason: snapshot.recoveryReason,
            executionMode: snapshot.executionMode,
            retryOf: snapshot.retryOf
        )
        XCTAssertEqual(restored, snapshot)

        XCTAssertThrowsError(try OperationSnapshot(
            restoring: snapshot.plan,
            attemptID: snapshot.attemptID,
            revision: snapshot.revision,
            state: .succeeded,
            phase: .committing,
            progress: snapshot.progress,
            effects: snapshot.effects,
            cancellationRequested: false,
            failure: nil,
            completion: nil,
            waitingPrerequisite: nil,
            recoveryReason: nil,
            executionMode: .normal,
            retryOf: nil
        )) {
            XCTAssertEqual($0 as? OperationSnapshotRestorationError, .invalidSnapshot)
        }
    }

    func testWidgetSuccessProjectionRetainsTheOriginalCommitReceipt() throws {
        let identity = operationIdentity()
        let digest = digest(0x51)
        let receipt = OperationCommitReceipt(
            operationID: identity.operationID,
            attemptID: identity.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: digest),
            observedEffectIDs: [EffectID(rawValue: uuid(52))],
            outcomeDigest: digest,
            committedAt: Date(timeIntervalSince1970: 100)
        )
        let summary = try WidgetOperationSummary(
            identity: identity,
            kind: .install,
            state: .succeeded,
            certainty: .confirmed,
            scope: scope(),
            scopeGeneration: ScopeGeneration(rawValue: 1),
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            commitReceipt: receipt
        )
        XCTAssertEqual(summary.commitReceipt, receipt)
        XCTAssertEqual(summary.committedAt, receipt.committedAt)
    }

    private func backupManifest(totalBytes: UInt64) throws -> BackupManifest {
        let installationID = InstallationID(rawValue: uuid(61))
        let accountID = AccountID(rawValue: uuid(62))
        let deviceID = DeviceID(rawValue: uuid(63))
        let scope = try Scope(installationID: installationID, accountID: accountID, deviceID: deviceID)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), device: DeviceGeneration(rawValue: 2))
        let key = InstalledApplicationKey(deviceID: deviceID, effectiveBundleID: EffectiveBundleID(rawValue: "org.example.app"))
        let digest = digest(0x64)
        let manifestReceipt = try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(rawValue: "backup-manifest")),
            byteCount: 1,
            storageReferenceID: uuid(65)
        )
        return try BackupManifest(
            restoring: BackupID(recordID: BackupRecordID(rawValue: uuid(66)), manifestDigest: BackupManifestDigest(digest: digest)),
            operation: operationIdentity(),
            scope: scope,
            generations: generations,
            installedApplicationID: InstalledAppID(rawValue: uuid(67)),
            installedKey: key,
            installedRevision: InstalledApplicationRevision(rawValue: 1),
            originalBundleID: OriginalBundleID(rawValue: "org.example.original"),
            effectiveBundleID: key.effectiveBundleID,
            capturedVersion: "1.0",
            capturedBuild: nil,
            sourceReleaseID: nil,
            deviceID: deviceID,
            accountID: accountID,
            teamID: nil,
            helper: try BackupHelperIdentity(
                effectiveBundleID: EffectiveBundleID(rawValue: "org.example.helper"),
                version: "1.0",
                artifact: artifact(byte: 0x68, kind: "helper")
            ),
            helperNonce: uuid(69),
            transferRootID: uuid(70),
            capturedAt: Date(timeIntervalSince1970: 100),
            operatingSystemVersion: "18.0",
            profileMappingRevision: 1,
            groupMappingRevision: 1,
            originalPayload: artifact(byte: 0x71, kind: "ipa"),
            originalSigner: nil,
            appGroups: [],
            expectedRoots: [.documents, .library],
            capturedRoots: [.documents, .library],
            exclusions: [],
            skippedEntries: [],
            entries: [],
            totalBytes: totalBytes,
            completeness: .complete,
            manifestReceipt: manifestReceipt,
            integrityEvidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest)
        )
    }

    private func artifact(byte: UInt8, kind: String) throws -> ArtifactRef {
        let contentDigest = digest(byte)
        return try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: contentDigest), kind: ArtifactKindID(rawValue: kind)),
            byteCount: 16,
            storageReferenceID: uuid(byte)
        )
    }

    private func operationIdentity() -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: uuid(80)), attemptID: AttemptID(rawValue: uuid(81)), requestID: RequestID(rawValue: uuid(82)))
    }

    private func scope() throws -> Scope {
        try Scope(installationID: InstallationID(rawValue: uuid(83)), accountID: AccountID(rawValue: uuid(84)), deviceID: DeviceID(rawValue: uuid(85)))
    }

    private func digest(_ byte: UInt8) -> SHA256Digest {
        try! SHA256Digest(bytes: Data(repeating: byte, count: 32))
    }

    private func uuid(_ lastByte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, lastByte))
    }
}
