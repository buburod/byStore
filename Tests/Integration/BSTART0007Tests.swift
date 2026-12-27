import Foundation
import XCTest
@testable import ByStoreDomain
@testable import ByStoreWorkflows

@MainActor
final class BSTART0007Tests: XCTestCase {
    func testDocumentIsInspectedBeforeDeferringPresentationAndDeliveredOnce() async throws {
        let f = try await ImportFixture(mode: .url)
        let workflow = f.workflow()
        XCTAssertEqual(f.intent.defaultSource, .url)
        assertWaiting(try await workflow.accept(f.intent, sceneIsActive: false))
        let counts = await f.owner.counts()
        XCTAssertEqual(counts.acquired, 1)
        XCTAssertEqual(counts.inspected, 1)
        let item = try await workflow.activate()
        XCTAssertEqual(item?.lease, f.lease)
        XCTAssertEqual(item?.manifest.artifactID, f.lease.artifact.id)
        let repeated = try await workflow.activate()
        XCTAssertNil(repeated)
        let final = await f.owner.counts()
        XCTAssertEqual(final.released, [])
    }

    func testColdURLHasNoAcquisitionAndRestartDoesNotReplayIt() async throws {
        let source = try XCTUnwrap(URL(string: "https://fixtures.example.org/private/path.ipa?item=private-value"))
        let f = try await ImportFixture(mode: .files, source: .remote(source))
        let workflow = f.workflow()
        assertWaiting(try await workflow.accept(f.intent, sceneIsActive: false))
        let before = await f.owner.counts()
        XCTAssertEqual(before.acquired, 0)
        let newSceneAfterRestart = f.workflow()
        let restored = try await newSceneAfterRestart.activate()
        XCTAssertNil(restored)
        let delivered = try await workflow.activate()
        XCTAssertEqual(delivered?.lease, f.lease)
        XCTAssertEqual(f.intent.defaultSource, .files)
        XCTAssertFalse(String(reflecting: f.intent).contains("private-value"))
        let after = await f.owner.counts()
        XCTAssertEqual(after.acquired, 1)
    }

    func testDeniedFileAndDisappearedSelectionPreserveOwnerFailure() async throws {
        for code in [FailureCode.userRejected, .unavailable] {
            let f = try await ImportFixture()
            let denied = f.failure(code, .unavailable)
            await f.owner.deny(denied)
            let workflow = f.workflow()
            do {
                _ = try await workflow.accept(f.intent, sceneIsActive: true)
                XCTFail("Expected explicit failure")
            } catch let failure as Failure {
                XCTAssertEqual(failure, denied)
            }
            let counts = await f.owner.counts()
            XCTAssertEqual(counts.acquired, 1)
            XCTAssertEqual(counts.inspected, 0)
            XCTAssertEqual(counts.released, [])
        }
    }

    func testHTTPWithoutConsentAndExpiredSelectionFailBeforeAcquisition() async throws {
        let url = try XCTUnwrap(URL(string: "http://fixtures.example.org/private.ipa"))
        let noConsent = try await ImportFixture(source: .remote(url))
        await assertFailure(.userRejected) {
            _ = try await noConsent.workflow().accept(noConsent.intent, sceneIsActive: true)
        }
        let expired = try await ImportFixture(deadline: 50)
        await assertFailure(.deadlineExceeded) {
            _ = try await expired.workflow().accept(expired.intent, sceneIsActive: false)
        }
        let counts1 = await noConsent.owner.counts()
        let counts2 = await expired.owner.counts()
        XCTAssertEqual(counts1.acquired + counts2.acquired, 0)
    }

    func testWrongScopeAfterAcquisitionReleasesOnlyTheMatchingLease() async throws {
        let f = try await ImportFixture()
        await f.owner.displaceScopeAfterAcquiring(try Scope(installationID: InstallationID(UUID())))
        let workflow = f.workflow()
        await assertFailure(.staleGeneration) { _ = try await workflow.accept(f.intent, sceneIsActive: true) }
        let counts = await f.owner.counts()
        XCTAssertEqual(counts.inspected, 0)
        XCTAssertEqual(counts.released, [f.lease.id])
    }

    func testUnknownAndForeignLeaseDoNotProduceOrReleaseAnUnrelatedArtifact() async throws {
        let f = try await ImportFixture()
        let unknown = f.failure(.unknownOutcome, .unknown)
        await f.owner.deny(unknown)
        let workflow = f.workflow()
        await assertFailure(.unknownOutcome) { _ = try await workflow.accept(f.intent, sceneIsActive: true) }
        let none = try await workflow.activate()
        XCTAssertNil(none)
        let afterUnknown = await f.owner.counts()
        XCTAssertEqual(afterUnknown.acquired, 1)
        XCTAssertEqual(afterUnknown.inspected, 0)
        let second = try await ImportFixture()
        let otherOperation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let foreign = try ArtifactLease(id: UUID(), artifact: second.lease.artifact, operation: otherOperation,
            scope: second.lease.scope, generations: second.lease.generations, deadline: second.lease.deadline,
            issuedAt: .init(uptimeNanoseconds: 1))
        await second.owner.setLease(foreign)
        await assertFailure(.unknownOutcome) { _ = try await second.workflow().accept(second.intent, sceneIsActive: true) }
        let counts = await second.owner.counts()
        XCTAssertEqual(counts.acquired, 1)
        XCTAssertEqual(counts.inspected, 0)
        XCTAssertEqual(counts.released, [])
    }

    func testDiscardAndArchiveFailureNeverExposeAPartialResult() async throws {
        let f = try await ImportFixture()
        let workflow = f.workflow()
        assertWaiting(try await workflow.accept(f.intent, sceneIsActive: false))
        await workflow.discardPending()
        let none = try await workflow.activate()
        XCTAssertNil(none)
        await f.owner.rejectInspection(f.failure(.integrityFailure, .unavailable))
        await assertFailure(.integrityFailure) { _ = try await workflow.accept(f.intent, sceneIsActive: true) }
        let counts = await f.owner.counts()
        XCTAssertEqual(counts.released, [f.lease.id, f.lease.id])
    }

    func testActivationDuringScopedCopyDeliversTheResultWhenTheCopyFinishes() async throws {
        let f = try await ImportFixture()
        await f.owner.pauseAcquisition()
        let workflow = f.workflow()
        let request = Task { try await workflow.accept(f.intent, sceneIsActive: false) }
        await f.owner.waitForAcquisition()
        let inFlight = try await workflow.activate()
        XCTAssertNil(inFlight)
        await assertFailure(.unavailable) { _ = try await workflow.accept(f.intent, sceneIsActive: true) }
        await f.owner.resumeAcquisition()
        guard case .ready(let result) = try await request.value else {
            return XCTFail("The foreground scene should receive the now-complete result")
        }
        XCTAssertEqual(result.lease, f.lease)
        let counts = await f.owner.counts()
        XCTAssertEqual(counts.acquired, 1)
    }

    func testDeactivationDuringURLAcquisitionDefersTheInspectedResult() async throws {
        let url = try XCTUnwrap(URL(string: "https://fixtures.example.org/fixture.ipa"))
        let f = try await ImportFixture(source: .remote(url))
        await f.owner.pauseAcquisition()
        let workflow = f.workflow()
        assertWaiting(try await workflow.accept(f.intent, sceneIsActive: false))
        let activation = Task { try await workflow.activate() }
        await f.owner.waitForAcquisition()
        await workflow.deactivate()
        await f.owner.resumeAcquisition()
        let inactive = try await activation.value
        XCTAssertNil(inactive)
        let resumed = try await workflow.activate()
        XCTAssertEqual(resumed?.lease, f.lease)
        let counts = await f.owner.counts()
        XCTAssertEqual(counts.acquired, 1)
        XCTAssertEqual(counts.inspected, 1)
    }

    func testCancellationAfterOwnerReadReleasesTheLeaseAndRetainsNoPendingItem() async throws {
        let f = try await ImportFixture()
        await f.owner.pauseAcquisition()
        let workflow = f.workflow()
        let request = Task { try await workflow.accept(f.intent, sceneIsActive: false) }
        await f.owner.waitForAcquisition()
        request.cancel()
        await f.owner.resumeAcquisition()
        await assertFailure(.cancelled) { _ = try await request.value }
        let none = try await workflow.activate()
        XCTAssertNil(none)
        let counts = await f.owner.counts()
        XCTAssertEqual(counts.released, [f.lease.id])
        XCTAssertEqual(counts.inspected, 0)
    }

    private func assertWaiting(_ delivery: DocumentImportDelivery, file: StaticString = #filePath, line: UInt = #line) {
        guard case .waitingForActivation = delivery else { return XCTFail("Expected deferred result", file: file, line: line) }
    }

    private func assertFailure(
        _ code: FailureCode, file: StaticString = #filePath, line: UInt = #line, run: () async throws -> Void
    ) async {
        do { try await run(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure { XCTAssertEqual(failure.code, code, file: file, line: line) }
        catch { XCTFail("Expected a typed failure", file: file, line: line) }
    }
}

private struct ImportFixture: Sendable {
    let owner: ImportOwner
    let intent: DocumentImportIntent
    let lease: ArtifactLease

    init(mode: M08AppImportSourceMode = .prompt, source: AcquisitionSource = .localSelection(UUID()),
         deadline: UInt64 = 1_000) async throws {
        let scope = try Scope(installationID: InstallationID(UUID()))
        let revision = ConfigurationRevision(rawValue: 1)
        let settingsScope = try SettingScope(identity: scope)
        let setting = ConfigurationSetting(identity: .init(id: try SettingID("SET-049"), scope: settingsScope),
                                          value: try SettingValue(string: mode.rawValue), businessOwner: .artifacts)
        let snapshot = try ConfigSnapshot(id: .init(scope: scope, schemaVersion: 1, revision: revision),
                                          scope: settingsScope, settings: [setting])
        let configuration = try await M08Settings.loadGlobalConfiguration(from: ImportConfiguration(snapshot: snapshot),
            expectedScope: settingsScope, expectedRevision: revision)
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let digest = try SHA256Digest(bytes: Data(repeating: 13, count: 32))
        let content = ArtifactContentDigest(digest: digest)
        let artifact = try ArtifactRef(id: .init(digest: content, kind: .init("ipa")), byteCount: 15,
                                       storageReferenceID: UUID())
        let manifestTarget = try ManifestTarget(path: .init(rawValue: "Payload/Private.app"), kind: .mainApplication,
            originalBundleID: .init("org.example.private"), executablePath: .init(rawValue: "Payload/Private.app/Private"),
            executableDigest: digest, infoPlistDigest: digest, byteCount: 15)
        let manifest = try BundleManifest(id: .init(digest: digest), artifactID: artifact.id, revision: 1,
            originalMainBundleID: .init("org.example.private"), targets: [manifestTarget], platform: .init("ios"),
            expandedByteCount: 15)
        let bounded = MonotonicDeadline(instant: .init(uptimeNanoseconds: deadline))
        let acquisition = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: digest)),
            operation: operation, scope: scope, generations: .init(), source: source,
            expectedDigest: content, expectedByteCount: 15, deadline: bounded)
        intent = try .init(acquisition: acquisition, configuration: .init(configuration: configuration),
                           acquisitionPolicy: .init(), archivePolicy: .init())
        lease = try .init(id: UUID(), artifact: artifact, operation: operation, scope: scope, generations: .init(),
                          deadline: bounded, issuedAt: .init(uptimeNanoseconds: 1))
        owner = ImportOwner(lease: lease, manifest: manifest)
    }

    func workflow() -> DocumentAndURLImport {
        DocumentAndURLImport(clock: ImportClock(), current: { await owner.context() },
            acquire: { try await owner.acquire($0, $1) }, inspect: { try await owner.inspect($0, $1) },
            release: { await owner.release($0) })
    }

    func failure(_ code: FailureCode, _ certainty: EffectCertainty) -> Failure {
        let input = intent.acquisition
        return Failure(classification: .init(domain: .artifact, code: code, phase: .acquiring,
            retry: certainty == .unknown ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: certainty == .unknown ? .reconcileEffect : .none),
            operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
    }
}

private actor ImportOwner {
    var lease: ArtifactLease
    let manifest: BundleManifest
    var scope: Scope
    var newScope: Scope?
    var acquisitionError: Failure?
    var inspectionError: Failure?
    var acquired = 0
    var inspected = 0
    var released: [UUID] = []
    var paused = false
    var blocked: CheckedContinuation<Void, Never>?
    var waiting: CheckedContinuation<Void, Never>?

    init(lease: ArtifactLease, manifest: BundleManifest) {
        self.lease = lease
        self.manifest = manifest
        scope = lease.scope
    }

    func context() -> (scope: Scope, generations: ContextGenerations) { (scope, .init()) }
    func counts() -> (acquired: Int, inspected: Int, released: [UUID]) { (acquired, inspected, released) }
    func deny(_ failure: Failure?) { acquisitionError = failure }
    func rejectInspection(_ failure: Failure) { inspectionError = failure }
    func setLease(_ value: ArtifactLease) { lease = value }
    func displaceScopeAfterAcquiring(_ value: Scope) { newScope = value }
    func pauseAcquisition() { paused = true }

    func waitForAcquisition() async {
        if blocked != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func resumeAcquisition() {
        let continuation = blocked
        blocked = nil
        paused = false
        continuation?.resume()
    }

    func acquire(_ input: AcquisitionSpec, _ policy: AcquisitionPolicy) async throws -> ArtifactLease {
        acquired += 1
        if let acquisitionError { throw acquisitionError }
        XCTAssertEqual(input.scope, scope)
        XCTAssertGreaterThan(policy.maximumCompressedBytes, 0)
        if paused {
            await withCheckedContinuation { continuation in
                blocked = continuation
                waiting?.resume()
                waiting = nil
            }
        }
        if let newScope { scope = newScope }
        return lease
    }

    func inspect(_ artifact: ArtifactRef, _ policy: ArchivePolicy) throws -> BundleManifest {
        inspected += 1
        if let inspectionError { throw inspectionError }
        XCTAssertEqual(artifact, lease.artifact)
        XCTAssertGreaterThan(policy.entryCount, 0)
        return manifest
    }

    func release(_ lease: ArtifactLease) { released.append(lease.id) }
}

private struct ImportClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 100) }
}

private struct ImportConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { snapshot }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CancellationError() }
}
