import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTART0011Tests: XCTestCase {
    func testDefaultChecksBindTheExactSelectedReleaseAndConfiguration() async throws {
        let fixture = try await VerificationFixture()
        let result = try fixture.verify()
        XCTAssertEqual(result.checks, [.platform, .minimumOS, .checksum, .fileSize, .bundleIdentifier, .appVersion, .buildVersion])
        XCTAssertEqual(result.release, fixture.release?.id)
        XCTAssertEqual(result.operation, fixture.lease.operation)
        XCTAssertEqual(result.configurationRevision, fixture.configuration.revision)
        XCTAssertEqual(result.bundleMatch, .exact)
        XCTAssertEqual(fixture.plan.acquisition.expectedByteCount, 100)
        XCTAssertFalse(String(reflecting: result).contains("private-sentinel"))
    }

    func testExplicitFileSizePreferenceControlsOnlyDeclaredSize() async throws {
        let fixture = try await VerificationFixture(overrides: ["SET-086": false], observedBytes: 101)
        let result = try fixture.verify()
        XCTAssertNil(fixture.plan.acquisition.expectedByteCount)
        XCTAssertFalse(result.checks.contains(.fileSize))
        XCTAssertTrue(result.checks.contains(.checksum))
        XCTAssertTrue(result.checks.contains(.appVersion))
    }

    func testOptionalChecksRejectWrongDigestSizeVersionAndBuild() async throws {
        let cases = [
            try await VerificationFixture(observedDigest: 3),
            try await VerificationFixture(observedBytes: 101),
            try await VerificationFixture(observedVersion: "1.1"),
            try await VerificationFixture(observedBuild: "9")
        ]
        for fixture in cases {
            assertFailure(.integrityFailure, fixture) { _ = try fixture.verify() }
        }
    }

    func testIndividualBundleVersionAndChecksumPreferencesStayIndependent() async throws {
        let bundle = try await VerificationFixture(overrides: ["SET-082": false], observedBundle: "org.example.other")
        let checksum = try await VerificationFixture(overrides: ["SET-085": false], observedDigest: 3)
        let version = try await VerificationFixture(overrides: ["SET-084": false], observedVersion: "1.1", observedBuild: "9")
        XCTAssertFalse(try bundle.verify().checks.contains(.bundleIdentifier))
        XCTAssertTrue(try bundle.verify().checks.contains(.checksum))
        XCTAssertFalse(try checksum.verify().checks.contains(.checksum))
        XCTAssertTrue(try checksum.verify().checks.contains(.fileSize))
        XCTAssertNil(checksum.plan.acquisition.expectedDigest)
        XCTAssertFalse(try version.verify().checks.contains(.appVersion))
        XCTAssertFalse(try version.verify().checks.contains(.buildVersion))
        XCTAssertTrue(try version.verify().checks.contains(.bundleIdentifier))
    }

    func testAbsentSourceHashSizeAndBuildRemainOptional() async throws {
        let fixture = try await VerificationFixture(providesDigestsAndSize: false, declaredBuild: nil)
        let result = try fixture.verify()
        XCTAssertEqual(result.checks, [.platform, .minimumOS, .bundleIdentifier, .appVersion])
        XCTAssertNil(fixture.plan.acquisition.expectedDigest)
        XCTAssertNil(fixture.plan.acquisition.expectedByteCount)
    }

    func testMasterPreferenceCannotSkipArtifactAndPlatformBinding() async throws {
        let fixture = try await VerificationFixture(overrides: ["SET-087": true], observedBundle: "org.example.other",
            observedDigest: 3, observedBytes: 101, observedVersion: "1.1", minimum: "99")
        XCTAssertNil(fixture.plan.acquisition.expectedDigest)
        XCTAssertNil(fixture.plan.acquisition.expectedByteCount)
        XCTAssertEqual(try fixture.verify().checks, [.platform])
        XCTAssertTrue(fixture.configuration.configuration.verificationPolicy.mandatoryStructuralSafetyEnabled)
        let foreign = try await VerificationFixture(observedDigest: 57)
        assertFailure(.integrityFailure, fixture) {
            _ = try fixture.verify(metadata: foreign.metadata)
        }
        let wrongPlatform = try await VerificationFixture(overrides: ["SET-087": true], observedPlatform: "tvos")
        assertFailure(.integrityFailure, wrongPlatform) { _ = try wrongPlatform.verify() }
    }

    func testMetadataLessImportRetainsIndependentDigestConstraints() async throws {
        let fixture = try await VerificationFixture(overrides: ["SET-087": true], declaredBundle: nil)
        let result = try fixture.verify()
        XCTAssertNil(result.release)
        XCTAssertEqual(result.checks, [.platform, .checksum, .fileSize])
        XCTAssertEqual(result.bundleMatch, .unchecked)
        let wrong = try await VerificationFixture(overrides: ["SET-087": true], declaredBundle: nil, observedDigest: 3)
        assertFailure(.integrityFailure, wrong) { _ = try wrong.verify() }
    }

    func testIgnitedCompatibilityIsLimitedToTheTwoPinnedIdentifiers() async throws {
        let pairs = [("ny.litritt.ignited", "com.litritt.ignited"), ("com.litritt.ignited", "ny.litritt.ignited")]
        for (declared, observed) in pairs {
            let fixture = try await VerificationFixture(declaredBundle: declared, observedBundle: observed)
            XCTAssertEqual(try fixture.verify().bundleMatch, .ignitedAlias)
        }
        let unrelated = try await VerificationFixture(declaredBundle: "org.example.private-sentinel", observedBundle: "ny.litritt.ignited")
        assertFailure(.integrityFailure, unrelated) { _ = try unrelated.verify() }
    }

    func testDolphinRetainsOriginalIdentityAndRequiresOwnerCustomization() async throws {
        let declared = "me.oatmealdome.dolphinios-njb"
        let observed = "me.oatmealdome.dolphinios"
        let fixture = try await VerificationFixture(declaredBundle: declared, observedBundle: observed)
        let result = try fixture.verify()
        XCTAssertEqual(result.bundleMatch, .dolphinCustomizationRequired)
        XCTAssertEqual(result.artifact, fixture.lease.artifact.id)
        XCTAssertEqual(fixture.metadata.manifest.originalMainBundleID.rawValue, observed)
        XCTAssertFalse(result.checks.contains(.bundleIdentifier))
        XCTAssertTrue(result.checks.contains(.checksum))
        let wrongVersion = try await VerificationFixture(declaredBundle: declared, observedBundle: observed, observedVersion: "99")
        assertFailure(.integrityFailure, wrongVersion) { _ = try wrongVersion.verify() }
    }

    func testMinimumOSAndScopeAreCheckedIndependently() async throws {
        let tooNew = try await VerificationFixture(minimum: "30.0")
        assertFailure(.invalidInput, tooNew) { _ = try tooNew.verify() }
        let disabled = try await VerificationFixture(overrides: ["SET-083": false], minimum: "30.0")
        XCTAssertFalse(try disabled.verify().checks.contains(.minimumOS))
        assertFailure(.staleGeneration, disabled) { _ = try disabled.verify(sourceGeneration: .init(rawValue: 2)) }
        let foreign = try Scope(installationID: .init(UUID()))
        assertFailure(.staleGeneration, disabled) { _ = try disabled.verify(scope: foreign) }
    }

    func testCancellationAndExpiredLeaseRefuseDelivery() async throws {
        let fixture = try await VerificationFixture()
        assertFailure(.deadlineExceeded, fixture) { _ = try fixture.verify(now: fixture.lease.deadline.instant) }
        let pending = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try fixture.verify()
        }
        do {
            _ = try await pending.value
            XCTFail("Cancelled verification returned a source result")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.operationID, fixture.lease.operation.operationID)
        }
    }

    private func assertFailure(_ expected: FailureCode, _ fixture: VerificationFixture, _ body: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        do {
            try body()
            XCTFail("Expected typed rejection", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.lease.operation.operationID, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains(fixture.lease.scope.installationID.rawValue.uuidString),
                           file: file, line: line)
        } catch { XCTFail("Expected normalized failure", file: file, line: line) }
    }
}

private struct VerificationFixture: Sendable {
    let lease: ArtifactLease
    let metadata: BundleMetadata
    let configuration: M08FrozenJobConfiguration
    let release: ReleaseDescriptor?
    let plan: SourceIntegrityVerification

    init(overrides: [String: Bool] = [:], declaredBundle: String? = "org.example.private-sentinel",
         observedBundle: String = "org.example.private-sentinel", observedDigest: UInt8 = 2,
         observedBytes: UInt64 = 100, observedVersion: String = "1.0", observedBuild: String = "1",
         minimum: String = "15.0", observedPlatform: String = "ios", providesDigestsAndSize: Bool = true,
         declaredBuild: String? = "1") async throws {
        let installation = InstallationID(UUID())
        let sourceID = SourceID(UUID())
        let application = declaredBundle.map { SourceApplicationKey(sourceID: sourceID, originalBundleID: .init($0)) }
        let scope = try Scope(installationID: installation, appID: application.map { .catalog($0) },
                              sourceID: application == nil ? nil : sourceID)
        let generations = ContextGenerations()
        let global = try Scope(installationID: installation)
        let settingsScope = try SettingScope(identity: global)
        let revision = ConfigurationRevision(rawValue: 8)
        let entries = try overrides.map { id, value in
            ConfigurationSetting(identity: .init(id: try SettingID(id), scope: settingsScope),
                value: SettingValue(boolean: value), businessOwner: .artifacts)
        }
        let snapshot = try ConfigSnapshot(id: .init(scope: global, schemaVersion: 1, revision: revision),
            scope: settingsScope, settings: entries)
        configuration = try await M08FrozenJobConfiguration(configuration: M08Settings.loadGlobalConfiguration(
            from: VerificationConfiguration(snapshot: snapshot), expectedScope: settingsScope, expectedRevision: revision))
        let url = URL(string: "https://private-sentinel.invalid/example.ipa")!
        let expected = try ArtifactContentDigest(digest: .init(bytes: Data(repeating: 2, count: 32)))
        let expectedBytes: UInt64? = providesDigestsAndSize ? 100 : nil
        let expectedDigest: ArtifactContentDigest? = providesDigestsAndSize ? expected : nil
        if let application {
            release = try ReleaseDescriptor(id: .init(UUID()), sourceAppID: .init(UUID()), sourceApplication: application,
                track: .init("stable"), version: .init("1.0"), build: declaredBuild.map { .init($0) }, platform: .init("ios"),
                descriptorDigest: .init(digest: expected.digest),
                catalogRevision: .init(sourceID: sourceID, revision: 1, sourceGeneration: .init(rawValue: 1), corpusDigest: expected.digest),
                artifactURL: url, contentDigest: expectedDigest, expectedByteCount: expectedBytes, operatingSystems: .init(), feedOrder: 1)
        } else { release = nil }

        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: revision,
            generations: generations, deadline: .init(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground)
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000))
        let selection = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: expected.digest)),
            operation: operation, scope: scope, generations: generations, source: release == nil ? .localSelection(UUID()) : .remote(url),
            expectedDigest: expectedDigest, expectedByteCount: expectedBytes, releaseID: release?.id, deadline: deadline)
        let digest = try SHA256Digest(bytes: Data(repeating: observedDigest, count: 32))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")),
            byteCount: observedBytes, storageReferenceID: UUID())
        lease = try ArtifactLease(id: UUID(), artifact: artifact, operation: operation, scope: scope, generations: generations,
            deadline: deadline, issuedAt: .init(uptimeNanoseconds: 1))
        let main = try ManifestTarget(path: .init(rawValue: "Payload/Private.app"), kind: .mainApplication,
            originalBundleID: .init(observedBundle), executablePath: .init(rawValue: "Payload/Private.app/Private"),
            executableDigest: digest, infoPlistDigest: digest, byteCount: 100)
        let manifest = try BundleManifest(id: .init(digest: digest), artifactID: artifact.id, revision: 1,
            originalMainBundleID: .init(observedBundle), targets: [main], platform: .init(observedPlatform),
            minimumOSVersion: minimum, expandedByteCount: 100)
        metadata = try BundleMetadata(manifest: manifest, version: .init(observedVersion), build: .init(observedBuild))
        plan = try SourceIntegrityVerification(selection: selection, release: release, context: context,
            configuration: configuration, targetOS: CatalogOSVersion("17.2"), platform: .init("ios"))
    }

    func verify(metadata: BundleMetadata? = nil, scope: Scope? = nil, sourceGeneration: SourceGeneration? = nil,
                now: MonotonicInstant = .init(uptimeNanoseconds: 100)) throws -> SourceIntegrityResult {
        try plan.verify(lease, metadata: metadata ?? self.metadata, scope: scope ?? lease.scope, generations: lease.generations,
            sourceGeneration: sourceGeneration ?? release?.catalogRevision.sourceGeneration, at: now)
    }
}

private struct VerificationConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { snapshot }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CancellationError() }
}
