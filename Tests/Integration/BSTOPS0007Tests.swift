@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTOPS0007Tests: XCTestCase {
    func testOpaqueFilesAndExplicitURLsUseTheSameConfirmedPipeline() async throws {
        for source in [AcquisitionSource.localSelection(UUID()), .remote(URL(string: "https://example.invalid/import.ipa")!)] {
            try await withSourcePipeline(source: source) { f in
                let request = try LocalIpaInstallation.Request(installation: f.installation())
                guard case .installed(_, let state, let resources, let cleanup) =
                    try await LocalIpaInstallation(pipeline: f.pipeline()).execute(request) else { return XCTFail() }
                XCTAssertNil(cleanup)
                XCTAssertEqual(state.currentRecord?.artifactID, f.material.artifact.id)
                XCTAssertEqual(state.currentRecord?.key, f.material.installed)
                XCTAssertNil(state.currentRecord?.releaseID)
                XCTAssertEqual(resources.signed?.parentArtifactID, f.material.artifact.id)
                XCTAssertFalse(f.events.contains("unexpected-catalog-review"))
                XCTAssertFalse(f.events.contains("select"))
                let saved = try await f.record(); XCTAssertEqual(saved, state.currentRecord)
            }
        }
    }

    func testForegroundConfirmationIsBoundToTheImportedAttempt() async throws {
        try await withSourcePipeline(.confirm, source: .localSelection(UUID())) { f in
            guard case .installed(_, _, let resources, _) =
                try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
            XCTAssertEqual(resources.approvals.count, 1)
            XCTAssertEqual(resources.approvals[0].request.operationID, f.material.operation.operationID)
            XCTAssertEqual(resources.prepared?.plan.approvals, resources.approvals)
        }
    }

    func testHeadlessPromptDefersWithoutProvisioningOrDispatch() async throws {
        try await withSourcePipeline(source: .localSelection(UUID()), interaction: .backgroundReadOnly) { f in
            guard case .recoveryRequired(let recovery) =
                try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.domain, .userInteraction)
            XCTAssertEqual(recovery.failure.phase, .awaitingDecision)
            XCTAssertEqual(recovery.failure.classification.retry, .userAction)
            XCTAssertFalse(f.events.contains("prepare"))
            XCTAssertFalse(f.events.contains("perform"))
            let saved = try await f.record(); XCTAssertNil(saved)
        }
    }

    func testRejectedOrStaleApprovalStartsNoOwnerMutation() async throws {
        for mode in [SourcePipelineFixture.Mode.decline, .staleConsent] {
            try await withSourcePipeline(mode, source: .localSelection(UUID())) { f in
                guard case .recoveryRequired =
                    try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
                XCTAssertFalse(f.events.contains("prepare"))
                XCTAssertFalse(f.events.contains("perform"))
            }
        }
    }

    func testUnavailableRouteStopsBeforeReadingTheImport() async throws {
        try await withSourcePipeline(.routeUnavailable, source: .localSelection(UUID())) { f in
            guard case .recoveryRequired(let recovery) =
                try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.code, .unavailable)
            XCTAssertFalse(f.events.contains("acquire"))
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    func testCancelledAdmissionDoesNotAcquireOrInstall() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let request = try LocalIpaInstallation.Request(installation: f.installation())
            let work = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await LocalIpaInstallation(pipeline: f.pipeline()).execute(request)
            }
            guard case .recoveryRequired(let recovery) = try await work.value else { return XCTFail() }
            XCTAssertEqual(recovery.failure.code, .cancelled)
            XCTAssertFalse(f.events.contains("acquire"))
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    func testCancellationAndDeadlineAfterPreparationPreserveTheOriginal() async throws {
        for mode in [SourcePipelineFixture.Mode.cancelAtPrepare, .expiredAfterSign] {
            try await withSourcePipeline(mode, source: .localSelection(UUID())) { f in
                let work = Task {
                    try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation()))
                }
                guard case .recoveryRequired(let recovery) = try await work.value else { return XCTFail() }
                XCTAssertNotNil(recovery.resources.original)
                XCTAssertFalse(f.events.contains("upload"))
                let saved = try await f.record(); XCTAssertNil(saved)
            }
        }
    }

    func testMalformedOriginalAndStalePreparationStopBeforeSigning() async throws {
        for mode in [SourcePipelineFixture.Mode.badManifest, .staleAfterPrepare] {
            try await withSourcePipeline(mode, source: .localSelection(UUID())) { f in
                guard case .recoveryRequired =
                    try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
                XCTAssertFalse(f.events.contains("sign"))
                XCTAssertFalse(f.events.contains("perform"))
            }
        }
    }

    func testBothVerificationBoundariesRejectUntrustedOutput() async throws {
        for mode in [SourcePipelineFixture.Mode.badSignature, .badVerify] {
            try await withSourcePipeline(mode, source: .localSelection(UUID())) { f in
                guard case .recoveryRequired(let recovery) =
                    try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
                XCTAssertEqual(recovery.failure.code, .integrityFailure)
                XCTAssertFalse(f.events.contains("upload"))
            }
        }
    }

    func testUnknownOutcomeKeepsTheOriginalAttemptAndCannotRedispatch() async throws {
        try await withSourcePipeline(.lost, source: .localSelection(UUID())) { f in
            let worker = LocalIpaInstallation(pipeline: f.pipeline())
            let request = try LocalIpaInstallation.Request(installation: f.installation())
            guard case .recoveryRequired(let recovery) = try await worker.execute(request) else { return XCTFail() }
            XCTAssertEqual(recovery.request.identity, f.material.operation)
            XCTAssertNotNil(recovery.installation)
            XCTAssertEqual(recovery.failure.effectCertainty, .unknown)
            let calls = f.events
            do { _ = try await worker.execute(request); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            XCTAssertEqual(f.events, calls)
        }
    }

    func testWrongReadbackCannotPublishSuccess() async throws {
        for mode in [SourcePipelineFixture.Mode.badInstalledRecord, .badExpiry, .badProfileUUID] {
            try await withSourcePipeline(mode, source: .localSelection(UUID())) { f in
                guard case .recoveryRequired =
                    try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
                XCTAssertFalse(f.events.contains("publish"))
                let saved = try await f.record(); XCTAssertNil(saved)
            }
        }
    }

    func testRollbackAndLostSaveRetainTheExactPublicationInputs() async throws {
        for mode in [SourcePipelineFixture.Mode.rollback, .unknownCommit] {
            try await withSourcePipeline(mode, source: .localSelection(UUID())) { f in
                guard case .recoveryRequired(let recovery) =
                    try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
                XCTAssertNotNil(recovery.installation?.publication)
                XCTAssertNotNil(recovery.resources.original)
                let saved = try await f.record(); XCTAssertEqual(saved != nil, mode == .unknownCommit)
            }
        }
    }

    func testCleanupFailureDoesNotEraseConfirmedInstallation() async throws {
        try await withSourcePipeline(.cleanup, source: .localSelection(UUID())) { f in
            guard case .installed(_, let state, _, let cleanup) =
                try await LocalIpaInstallation(pipeline: f.pipeline()).execute(.init(installation: f.installation())) else { return XCTFail() }
            XCTAssertNotNil(cleanup)
            let saved = try await f.record(); XCTAssertEqual(saved, state.currentRecord)
        }
    }

    func testManifestIdentityIsIndependentOfTheArchiveContentDigest() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let other = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x7F, count: 32))
            let selection = try SelectionContext(scope: f.selection.scope,
                selectedApplications: [.imported(artifactID: f.material.artifact.id, manifestID: .init(digest: other),
                    originalBundleID: f.material.manifest.originalMainBundleID)],
                configurationRevision: f.selection.configurationRevision, generations: f.selection.generations,
                interactionPolicy: f.selection.interactionPolicy, deadline: f.selection.deadline)
            let input = try FullInstallation.Request(command: .install, selection: selection, operation: f.plan,
                attempt: f.material.operation.attemptID, acquisition: f.acquisition, journal: f.initial,
                originalBundleID: f.material.manifest.originalMainBundleID)
            _ = try LocalIpaInstallation.Request(installation: input)
        }
    }

    func testForeignImportScopeAndContentCannotAcquireAuthority() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let a = f.acquisition
            let foreign = try Scope(installationID: .init(UUID()), accountID: a.scope.accountID,
                teamID: a.scope.teamID, deviceID: a.scope.deviceID, appID: a.scope.appID)
            let input = try AcquisitionSpec(download: a.download, operation: a.operation, scope: foreign,
                generations: a.generations, source: a.source, expectedDigest: a.expectedDigest,
                expectedByteCount: a.expectedByteCount, deadline: a.deadline)
            XCTAssertThrowsError(try FullInstallation.Request(command: .install, selection: f.selection,
                operation: f.plan, attempt: a.operation.attemptID, acquisition: input, journal: f.initial,
                originalBundleID: f.material.manifest.originalMainBundleID)) {
                    XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
                }
            let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x7E, count: 32))
            let selection = try SelectionContext(scope: f.selection.scope,
                selectedApplications: [.imported(artifactID: .init(digest: .init(digest: digest), kind: .init("ipa")),
                    manifestID: nil, originalBundleID: f.material.manifest.originalMainBundleID)],
                configurationRevision: f.selection.configurationRevision, generations: f.selection.generations,
                interactionPolicy: f.selection.interactionPolicy, deadline: f.selection.deadline)
            let mismatched = try FullInstallation.Request(command: .install, selection: selection, operation: f.plan,
                attempt: a.operation.attemptID, acquisition: a, journal: f.initial,
                originalBundleID: f.material.manifest.originalMainBundleID)
            XCTAssertThrowsError(try LocalIpaInstallation.Request(installation: mismatched)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
            XCTAssertTrue(f.events.isEmpty)
        }
    }

    func testCatalogSelectionsCannotMasqueradeAsImportedFiles() async throws {
        try await withSourcePipeline { f in
            XCTAssertThrowsError(try LocalIpaInstallation.Request(installation: f.installation())) { error in
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
                XCTAssertFalse(String(reflecting: error).contains("private"))
            }
        }
    }

    func testRetainedDocumentIngressIsCapturedWhileInactiveAndDeliveredOnce() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let m = f.material
            let global = try SettingScope(installationID: m.base.installation)
            let configuration = try await M08Settings.loadGlobalConfiguration(from: f.configuration,
                expectedScope: global, expectedRevision: f.plan.context.configurationRevision)
            let intent = try DocumentImportIntent(acquisition: f.acquisition,
                configuration: .init(configuration: configuration), acquisitionPolicy: .init(), archivePolicy: .init())
            let ingress = DocumentAndURLImport(clock: f, current: { (m.scope.scope, m.scope.generations) },
                acquire: { input, _ in
                    XCTAssertEqual(input, f.acquisition)
                    f.note("capture-token")
                    return try ArtifactLease(id: UUID(), artifact: m.artifact, operation: m.operation,
                        scope: m.scope.scope, generations: m.scope.generations, deadline: m.deadline, issuedAt: f.now())
                }, inspect: { _, _ in f.note("inspect-token"); return m.manifest },
                release: { _ in f.note("release-token") })
            guard case .waitingForActivation = try await ingress.accept(intent, sceneIsActive: false) else { return XCTFail() }
            XCTAssertEqual(f.events, ["capture-token", "inspect-token"])
            let ready = try await ingress.activate(); XCTAssertEqual(ready?.manifest, m.manifest)
            let repeated = try await ingress.activate(); XCTAssertNil(repeated)
            XCTAssertFalse(f.events.contains("perform"))
        }
    }
}
