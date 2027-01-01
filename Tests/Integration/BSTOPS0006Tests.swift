@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTOPS0006Tests: XCTestCase {
    func testCatalogChoiceAndInstalledDestinationRemainDistinct() throws {
        let f = SourceInstallSelectionFixture()
        let context = try SelectionContext(scope: f.scope,
            selectedApplications: [.catalog(key: f.source, releaseID: f.release)],
            configurationRevision: .init(rawValue: 1), generations: f.generations,
            interactionPolicy: .foreground, deadline: f.deadline)
        XCTAssertEqual(context.scope.appID, .installed(f.slot))
        XCTAssertEqual(context.selectedApplications.first?.sourceApplicationKey, f.source)
        XCTAssertTrue(context.expectedInstalledRevisions.isEmpty)
    }

    func testImportedChoiceCanFreezeItsExactNewDestination() throws {
        let f = SourceInstallSelectionFixture()
        let hash = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let artifact = ArtifactID(digest: .init(digest: hash), kind: .init("ipa"))
        let context = try SelectionContext(scope: Scope(installationID: f.scope.installationID,
            deviceID: f.slot.deviceID, appID: .installed(f.slot)),
            selectedApplications: [.imported(artifactID: artifact, manifestID: nil, originalBundleID: f.source.originalBundleID)],
            configurationRevision: .init(rawValue: 1), generations: f.generations,
            interactionPolicy: .foreground, deadline: f.deadline)
        XCTAssertEqual(context.scope.appID, .installed(f.slot))
        XCTAssertTrue(context.expectedInstalledRevisions.isEmpty)
    }

    func testCatalogCanFreezeAReleaseForTheExactInstallationDestination() throws {
        let f = SourceInstallSelectionFixture()
        let digest = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let sourceScope = try Scope(installationID: f.scope.installationID, deviceID: f.slot.deviceID,
            appID: .catalog(f.source), sourceID: f.source.sourceID)
        let context = CatalogRequestContext(operation: operation, scope: sourceScope, generations: f.generations,
            sourceGeneration: .init(rawValue: 1), deadline: f.deadline)
        let revision = CatalogRevision(sourceID: f.source.sourceID, revision: 1,
            sourceGeneration: context.sourceGeneration, corpusDigest: digest)
        let target = try TargetCompatibility(sourceApplication: f.source, operatingSystem: .init("15.0"),
            platform: .init("ios"), catalogRevision: revision, context: context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: digest)), installationScope: f.scope)
        XCTAssertEqual(target.acquisitionScope.appID, .installed(f.slot))
        XCTAssertEqual(target.sourceApplication, f.source)
        XCTAssertThrowsError(try ReleaseQuery(sourceApplication: f.source, targetOS: .init("15.0"),
            platform: .init("ios"), catalogRevision: revision, context:
                .init(operation: operation, scope: f.scope, generations: f.generations, sourceGeneration: .init(rawValue: 1), deadline: f.deadline)))
    }

    func testForeignSourceCannotBindTheSameDestinationContext() throws {
        let f = SourceInstallSelectionFixture()
        let foreign = SourceApplicationKey(sourceID: .init(UUID()), originalBundleID: f.source.originalBundleID)
        XCTAssertThrowsError(try SelectionContext(scope: Scope(installationID: f.scope.installationID,
            deviceID: f.slot.deviceID, appID: .installed(f.slot), sourceID: f.source.sourceID),
            selectedApplications: [.catalog(key: foreign, releaseID: f.release)],
            configurationRevision: .init(rawValue: 1), generations: f.generations,
            interactionPolicy: .foreground, deadline: f.deadline)) { error in
                XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
            }
    }
}

private struct SourceInstallSelectionFixture {
    let source = SourceApplicationKey(sourceID: .init(UUID()), originalBundleID: .init("private.source.application"))
    let release = ReleaseID(UUID())
    let slot = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init("private.destination.application"))
    let generations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))
    var scope: Scope { try! .init(installationID: .init(UUID(uuidString: "C65DDBE8-1736-4546-BE3D-DF33F76AEF17")!),
        deviceID: slot.deviceID, appID: .installed(slot)) }
}

extension BSTOPS0006Tests {
    func testSourceInstallRunsOrderedOwnersAndCommitsOriginalAndExactSlot() async throws {
        try await withSourcePipeline { f in
            let result = try await f.source().execute(f.sourceRequest)
            if case .recoveryRequired(let recovery) = result {
                print("Installation diagnostic", recovery.failure.domain, recovery.failure.code, recovery.failure.phase,
                    "device", recovery.installation?.primary.phase as Any, "stages", f.events)
            }
            guard case .installed(let event, let state, _, let cleanup) = result else {
                return XCTFail("No confirmed source installation")
            }
            XCTAssertNil(cleanup)
            XCTAssertEqual(event.terminalSnapshot?.state, .succeeded)
            XCTAssertEqual(state.currentRecord?.artifactID, f.material.artifact.id)
            XCTAssertEqual(state.currentRecord?.manifestID, f.material.manifest.id)
            XCTAssertEqual(state.currentRecord?.releaseID, f.acquisition.releaseID)
            XCTAssertEqual(state.currentRecord?.key, f.material.installed)
            XCTAssertEqual(state.currentRecord?.profileBindings.count, 3)
            let stages = f.events.filter { ["select","acquire","inspect","prepare","sign","verify","package","upload","perform","publish","release-borrows"].contains($0) }
            XCTAssertEqual(stages, ["select","acquire","inspect","prepare","sign","verify","package","upload","perform","publish","release-borrows"])
            let saved = try await f.record()
            XCTAssertEqual(saved, state.currentRecord)
            try await f.store.close()
            let reopened = try await f.material.open()
            let owner = try AppManagementRepository(store: reopened, schema: f.material.schema,
                installationID: f.material.base.installation,
                generations: ConfigurationGenerationFenceCoordinator(initial: [f.material.scope.scope:f.material.scope.generations], clock: f.material.clock),
                clock: f.material.clock)
            let found = try await owner.record(f.installedID, scope: f.material.scope.scope,
                generations: f.material.scope.generations, deadline: f.material.deadline)
            XCTAssertEqual(found, saved)
            try await reopened.close()
        }
    }

    func testSourceRemovedDuringDownloadCannotStartInspectionOrInstallation() async throws {
        try await withSourcePipeline(.removedAfterDownload) { f in
            guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.code, .unavailable)
            XCTAssertNotNil(recovery.resources.original)
            XCTAssertEqual(f.events, ["select","acquire","release-borrows"])
            let saved = try await f.record(); XCTAssertNil(saved)
        }
    }

    func testWrongOriginalAndStalePreparationStopBeforeSigning() async throws {
        for mode in [SourcePipelineFixture.Mode.badManifest, .staleAfterPrepare] {
            try await withSourcePipeline(mode) { f in
                guard case .recoveryRequired = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
                XCTAssertFalse(f.events.contains("sign"))
                XCTAssertFalse(f.events.contains("perform"))
                let saved = try await f.record(); XCTAssertNil(saved)
            }
        }
    }

    func testRejectedSigningAndIndependentVerificationCannotReachUpload() async throws {
        for mode in [SourcePipelineFixture.Mode.badSignature, .badVerify] {
            try await withSourcePipeline(mode) { f in
                guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
                XCTAssertEqual(recovery.failure.code, .integrityFailure)
                XCTAssertFalse(f.events.contains("upload"))
                let saved = try await f.record(); XCTAssertNil(saved)
            }
        }
    }

    func testWrongTransferVersionIsRejectedBeforeDeviceDispatch() async throws {
        try await withSourcePipeline(.wrongUpload) { f in
            guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.code, .staleGeneration)
            XCTAssertFalse(f.events.contains("perform"))
            let saved = try await f.record(); XCTAssertNil(saved)
        }
    }

    func testUnknownDeviceOutcomeKeepsExactOriginalAttemptAndResources() async throws {
        try await withSourcePipeline(.lost) { f in
            let worker = f.source()
            guard case .recoveryRequired(let recovery) = try await worker.execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.effectCertainty, .unknown)
            XCTAssertNotNil(recovery.installation)
            XCTAssertNotNil(recovery.resources.original)
            XCTAssertNotNil(recovery.resources.packaged)
            XCTAssertEqual(recovery.request.identity, f.material.operation)
            let before = f.events
            do { _ = try await worker.execute(f.sourceRequest); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            XCTAssertEqual(f.events, before)
            let saved = try await f.record(); XCTAssertNil(saved)
        }
    }

    func testWrongInstalledMetadataCannotPublishEvenAfterNativeSuccess() async throws {
        try await withSourcePipeline(.badInstalledRecord) { f in
            guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.code, .integrityFailure)
            XCTAssertFalse(f.events.contains("publish"))
            let saved = try await f.record(); XCTAssertNil(saved)
        }
    }

    func testAtomicRollbackAndLostCommitReceiptRetainOriginalPublication() async throws {
        for mode in [SourcePipelineFixture.Mode.rollback, .unknownCommit] {
            try await withSourcePipeline(mode) { f in
                guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
                XCTAssertNotNil(recovery.installation?.publication)
                XCTAssertNotNil(recovery.resources.original)
                let saved = try await f.record()
                XCTAssertEqual(saved != nil, mode == .unknownCommit)
            }
        }
    }

    func testBorrowReleaseFailureIsSeparateFromConfirmedInstallation() async throws {
        try await withSourcePipeline(.cleanup) { f in
            guard case .installed(_, let state, _, let cleanup) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertNotNil(cleanup)
            let saved = try await f.record(); XCTAssertEqual(saved, state.currentRecord)
        }
    }

    func testCancellationAndExpiredDeadlineStopNewStagesAndReleaseBorrows() async throws {
        for mode in [SourcePipelineFixture.Mode.cancelAtPrepare, .expiredAfterSign] {
            try await withSourcePipeline(mode) { f in
                let task = Task { try await f.source().execute(f.sourceRequest) }
                guard case .recoveryRequired(let recovery) = try await task.value else { return XCTFail() }
                XCTAssertEqual(recovery.failure.code, mode == .cancelAtPrepare ? .cancelled : .deadlineExceeded)
                XCTAssertFalse(f.events.contains("upload"))
                XCTAssertEqual(f.events.filter { $0 == "release-borrows" }.count, 1)
            }
        }
    }

    func testUnsubmittedTransferLeaseIsReleasedAfterStaleAuthority() async throws {
        try await withSourcePipeline(.staleAfterUpload) { f in
            guard case .recoveryRequired = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertFalse(f.events.contains("perform"))
            XCTAssertEqual(f.events.filter { $0 == "drain" }.count, 1)
        }
    }

    func testObserveOnlyRecoveryCannotStartAnyInstallationOwnerWork() async throws {
        try await withSourcePipeline { f in
            let reducer = OperationReducer()
            let uncertain = try reducer.reduce(f.initial, .init(operationID: f.initial.operationID,
                attemptID: f.initial.attemptID, expectedRevision: f.initial.revision,
                payload: .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.commitOutcomeUnknown))))
            let observing = try reducer.reduce(uncertain, .init(operationID: uncertain.operationID,
                attemptID: uncertain.attemptID, expectedRevision: uncertain.revision,
                payload: .transition(to: .running, evidence: .beginObserveOnlyReconciliation)))
            XCTAssertEqual(observing.executionMode, .observationOnly)
            XCTAssertTrue(observing.effects.isEmpty)
            let r = f.sourceRequest
            XCTAssertThrowsError(try SourceBasedInstallation.Request(release: r.release, target: r.target,
                selection: r.selection, operation: r.operation, journal: observing))
            XCTAssertThrowsError(try FullInstallation.Request(command: .install, selection: r.selection,
                operation: r.operation, attempt: observing.attemptID, acquisition: f.acquisition,
                journal: observing, originalBundleID: f.material.manifest.originalMainBundleID))
            XCTAssertTrue(f.events.isEmpty)
        }
    }

    func testCatalogWriterFreezesTheInstallationDestinationAndReplaysExactly() async throws {
        try await withSourcePipeline { f in
            let m = f.material
            let catalog = try CatalogRepository(store: f.store, schema: m.schema, installationID: m.base.installation,
                artifacts: f.artifacts, clock: m.clock,
                generations: ConfigurationGenerationFenceCoordinator(initial: [
                    try Scope(installationID: m.base.installation): .init(),
                    f.sourceRequest.target.context.scope: f.sourceRequest.target.context.generations
                ], clock: m.clock))
            let context = CatalogRequestContext(operation: m.operation,
                scope: try .init(installationID: m.base.installation), generations: .init(),
                sourceGeneration: .init(rawValue: 1), deadline: m.deadline)
            let url = try XCTUnwrap(URL(string: "https://source.example.invalid/catalog.json"))
            let admission = SourceAddValidation(installation: m.base.installation, clock: m.clock,
                observe: { try await catalog.sourceAdmissionSnapshot(context: $0) },
                fetch: { _, _ in .init(data: f.feed.originalFeed, finalURL: url) },
                publish: { id, url, candidate, consent, expected, batch, corpus in
                    try await catalog.add(id, originalURL: url, candidate: candidate, consent: consent,
                        expected: expected, batchID: batch, initialCorpus: corpus)
                })
            let key = f.sourceRequest.target.sourceApplication
            let proposal = try await admission.preview(.init(url: url, context: context),
                policy: .init(context: context, expectedRevision: 0), sourceID: key.sourceID)
            let consent = try SourceConsent(decisionID: .init(UUID()), candidate: proposal.candidate,
                trustChoice: .metadataAndReleaseSelection, context: context, expiresAt: m.deadline)
            _ = try await admission.add(proposal, consent: consent, batchID: UUID())
            let saved = try await catalog.source(key.sourceID, deadline: m.deadline)
            let revision = try XCTUnwrap(saved?.lastGood)
            let query = try ReleaseQuery(sourceApplication: key, targetOS: .init("15.0"), platform: .init("ios"),
                catalogRevision: revision, context: f.sourceRequest.target.context)
            let releases = try await catalog.releases(query)
            let release = try XCTUnwrap(releases.first)
            let target = try TargetCompatibility(sourceApplication: key, operatingSystem: query.targetOS, platform: query.platform,
                catalogRevision: revision, context: query.context, download: f.sourceRequest.target.download,
                installationScope: m.scope.scope)
            let actual = try await catalog.select(release.id, target: target,
                expected: catalog.revision(deadline: m.deadline), batchID: UUID())
            let replay = try await catalog.select(release.id, target: target,
                expected: catalog.revision(deadline: m.deadline), batchID: UUID())
            XCTAssertEqual(actual, replay)
            XCTAssertEqual(actual.operation, m.operation)
            XCTAssertEqual(actual.releaseID, release.id)
            XCTAssertEqual(actual.expectedDigest, .init(digest: m.digest))
            XCTAssertEqual(actual.scope, m.scope.scope)
            XCTAssertNil(actual.scope.sourceID)
            let retained = try await catalog.historicalSelection(operation: m.operation, deadline: m.deadline)
            XCTAssertEqual(retained, release)
        }
    }

    func testWrongProvisioningFactsCannotBecomeInstalledMetadata() async throws {
        for mode in [SourcePipelineFixture.Mode.badExpiry, .badProfileUUID] {
            try await withSourcePipeline(mode) { f in
                guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else {
                    return XCTFail("Unverified provisioning facts reached installed state")
                }
                XCTAssertEqual(recovery.failure.code, .integrityFailure)
                XCTAssertFalse(f.events.contains("publish"))
                let saved = try await f.record(); XCTAssertNil(saved)
            }
        }
    }

    func testJournalFailureBeforeSubmissionReleasesTheUnusedDeviceLease() async throws {
        try await withSourcePipeline(.journalFailure) { f in
            guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertNotNil(recovery.installation)
            XCTAssertFalse(f.events.contains("perform"))
            XCTAssertEqual(f.events.filter { $0 == "drain" }.count, 1)
            let saved = try await f.record(); XCTAssertNil(saved)
        }
    }

    func testReaderFailureUsesTheRedactedTypedBoundary() async throws {
        try await withSourcePipeline(.readerFailure) { f in
            do { _ = try await f.source().execute(f.sourceRequest); XCTFail() }
            catch {
                XCTAssertEqual((error as? Failure)?.code, .backendFailure)
                XCTAssertFalse(String(describing: error).contains("private-source-reader-sentinel"))
                XCTAssertFalse(String(reflecting: error).contains("private-source-reader-sentinel"))
            }
            XCTAssertTrue(f.events.isEmpty)
        }
    }

    func testApprovedCustomizationAndRemovedExtensionsReachTheCommonPipeline() async throws {
        for mode in [SourcePipelineFixture.Mode.customName, .customRemove] {
            try await withSourcePipeline(mode) { f in
                guard case .installed(_, let state, let resources, _) = try await f.source().execute(f.sourceRequest) else {
                    return XCTFail("Approved customizations cannot become an unsupported install branch")
                }
                let prepared = try XCTUnwrap(resources.prepared)
                let signing = try XCTUnwrap(prepared.plan.signingPlan)
                XCTAssertNotNil(prepared.stage.appliedCustomizationDigest)
                if mode == .customRemove {
                    let main = f.material.manifest.targets.filter { $0.kind == .mainApplication }
                    let graph = try BundleManifest(id: prepared.stage.manifestID, artifactID: signing.sourceArtifactID,
                        revision: 2, originalMainBundleID: f.material.manifest.originalMainBundleID, targets: main,
                        platform: f.material.manifest.platform, expandedByteCount: 1)
                    _ = try SignedBundleExpectations(manifest: graph, approvedTargets: [f.material.targets[0]], plan: signing)
                    XCTAssertThrowsError(try SignedBundleExpectations(manifest: f.material.manifest,
                        approvedTargets: f.material.targets, plan: signing))
                    XCTAssertThrowsError(try SigningPlan(operation: f.material.operation, context: f.plan.context,
                        originalArtifact: f.material.artifact, manifest: f.material.manifest,
                        artifactPlanDigest: signing.artifactPlanDigest, profileSet: signing.profileSet,
                        identitySelection: f.material.selection, enginePolicyRevision: 1))
                    let profiles = signing.profileSet
                    let empty = try ProfileSet(scope: profiles.scope, operation: profiles.operation,
                        planRevision: profiles.planRevision, revision: profiles.revision, assignments: [], receipt: profiles.receipt)
                    XCTAssertThrowsError(try SigningPlan(operation: f.material.operation, context: f.plan.context,
                        originalArtifact: f.material.artifact, manifest: f.material.manifest,
                        artifactPlanDigest: signing.artifactPlanDigest, profileSet: empty,
                        identitySelection: f.material.selection, customizationDigest: signing.customizationDigest, enginePolicyRevision: 1))
                }
                XCTAssertEqual(state.currentRecord?.extensions.count, mode == .customRemove ? 0 : 2)
                XCTAssertEqual(state.currentRecord?.artifactID, f.material.artifact.id)
            }
        }
    }

    func testInstallConfirmationIsOperationBoundAndPreservedInTheFinalPlan() async throws {
        try await withSourcePipeline(.confirm) { f in
            guard case .installed(_, _, let resources, _) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertEqual(f.events.filter { $0 == "confirm" }.count, 1)
            XCTAssertEqual(resources.approvals.count, 1)
            XCTAssertEqual(resources.prepared?.plan.approvals, resources.approvals)
            XCTAssertEqual(resources.approvals.first?.request.operationID, f.material.operation.operationID)
        }
    }

    func testDeclinedOrStaleConfirmationCannotCreateProfilesOrInstall() async throws {
        for mode in [SourcePipelineFixture.Mode.decline, .staleConsent] {
            try await withSourcePipeline(mode) { f in
                guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
                XCTAssertEqual(recovery.failure.code, mode == .decline ? .userRejected : .staleGeneration)
                XCTAssertFalse(f.events.contains("prepare"))
                XCTAssertFalse(f.events.contains("perform"))
            }
        }
    }

    func testRejectedAdvertisedPermissionReviewStaysBeforeProvisioning() async throws {
        try await withSourcePipeline(.permissionDecline) { f in
            guard case .recoveryRequired(let recovery) = try await f.source().execute(f.sourceRequest) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.code, .userRejected)
            XCTAssertTrue(f.events.contains("permission-decision"))
            XCTAssertFalse(f.events.contains("prepare"))
        }
    }

    func testSourceInstallationResultAndErrorsDoNotRenderPrivateIdentities() async throws {
        try await withSourcePipeline(.lost) { f in
            let result = try await f.source().execute(f.sourceRequest)
            let rendered = String(describing: result) + String(reflecting: result)
                + String(reflecting: f.sourceRequest)
            for sentinel in ["org.example.private.main", f.material.base.installation.rawValue.uuidString,
                             f.material.installed.deviceID.rawValue.uuidString, "private-original.ipa"] {
                XCTAssertFalse(rendered.contains(sentinel))
            }
        }
    }
}

private func withSourcePipeline(_ mode: SourcePipelineFixture.Mode = .success,
                                _ body: (SourcePipelineFixture) async throws -> Void) async throws {
    let f = try await SourcePipelineFixture(mode: mode)
    do { try await body(f); try await f.store.close(); f.material.cleanup() }
    catch { try? await f.store.close(); f.material.cleanup(); throw error }
}


private final class SourcePipelineFixture: @unchecked Sendable, MonotonicClock {
    enum Mode: Sendable { case success, removedAfterDownload, badManifest, staleAfterPrepare, badSignature, badVerify,
        wrongUpload, lost, badInstalledRecord, rollback, unknownCommit, cleanup, cancelAtPrepare, expiredAfterSign, staleAfterUpload,
        confirm, decline, staleConsent, permissionDecline, customName, customRemove, readerFailure, journalFailure, badExpiry, badProfileUUID }
    let material: InstallMaterialFixture
    let store: PrivateStore
    let repository: AppManagementRepository
    let artifacts: ArtifactsRepository
    let sourceRequest: SourceBasedInstallation.Request
    let acquisition: AcquisitionSpec
    let plan: OperationPlan
    let initial: OperationSnapshot
    let selection: SelectionContext
    let feed: DecodedCatalogSource
    let configuration: InstallMaterialConfiguration
    let mode: Mode
    let installedID = InstalledAppID(UUID())
    let verification: VerificationPolicy
    private let lock = NSLock()
    private var logs: [String] = []
    private var ticks: UInt64 = 10
    private var originalLease: OriginalPayloadLease?
    var events: [String] { lock.withLock { logs } }
    func note(_ value: String) { lock.withLock { logs.append(value) } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func move(_ value: UInt64) { lock.withLock { ticks = value } }

    init(mode: Mode = .success) async throws {
        self.mode = mode
        verification = try .init(revision: 1)
        let f = try InstallMaterialFixture()
        material = f
        let store = try await f.open()
        self.store = store
        let before = try await f.request(store, sources: .new)
        plan = before.operation
        let generations = ConfigurationGenerationFenceCoordinator(initial: [f.scope.scope: f.scope.generations], clock: f.clock)
        let repo = try AppManagementRepository(store: store, schema: f.schema, installationID: f.base.installation,
            generations: generations, clock: f.clock)
        repository = repo
        artifacts = ArtifactsRepository(store: store, schema: f.schema, files: f.files, rootID: f.base.rootID, clock: f.clock)
        let state = try await Self.start(before.operation, f.operation, f: f, repo: repo)
        initial = state
        let source = SourceApplicationKey(sourceID: InstallMaterialFixture.sourceID, originalBundleID: f.manifest.originalMainBundleID)
        let sourceScope = try Scope(installationID: f.base.installation, accountID: f.scope.accountID, teamID: f.scope.teamID,
            deviceID: f.installed.deviceID, appID: .catalog(source), sourceID: source.sourceID)
        let context = CatalogRequestContext(operation: f.operation, scope: sourceScope, generations: f.scope.generations,
            sourceGeneration: .init(rawValue: 1), deadline: f.deadline)
        let body: [String:Any] = ["name":"Fixture source", "version":2, "apps":[[
            "name":"Private app", "bundleIdentifier":source.originalBundleID.rawValue, "developerName":"Fixture",
            "localizedDescription":"Fixture", "iconURL":"https://example.invalid/icon.png",
            "versions":[["version":"1", "buildVersion":"1", "date":"2025-01-03",
                "downloadURL":"https://downloads.example.invalid/private-original.ipa",
                "sha256":f.digest.hex, "size":f.artifact.byteCount]],
            "appPermissions":["entitlements":mode == .permissionDecline ? ["private.fixture.permission"] : [],
                              "privacy":[:]]
        ]]]
        let bytes = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let feedContext = CatalogRequestContext(operation: f.operation,
            scope: try .init(installationID: f.base.installation, sourceID: source.sourceID),
            generations: .init(), sourceGeneration: .init(rawValue: 1), deadline: f.deadline)
        let sourceInput = SourceInput(url: URL(string:"https://source.example.invalid/catalog.json")!, context: feedContext)
        let decoded = try LegacyAndModernSourceFormats.decode(bytes, input: sourceInput,
            policy: FetchPolicy(context: feedContext, expectedRevision: 1), clock: f.clock)
        feed = decoded
        let item = try XCTUnwrap(decoded.apps.first?.releases.first)
        let revision = CatalogRevision(sourceID: source.sourceID, revision: 2,
            sourceGeneration: context.sourceGeneration, corpusDigest: decoded.payloadDigest)
        let target = try TargetCompatibility(sourceApplication: source, operatingSystem: .init("15.0"), platform: .init("ios"),
            catalogRevision: revision, context: context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: f.digest)), installationScope: f.scope.scope)
        let release = try ReleaseDescriptor(id: .init(UUID()), sourceAppID: .init(UUID()), sourceApplication: source,
            track: item.track, version: item.version, build: item.build, platform: .init("ios"),
            descriptorDigest: item.descriptorDigest, catalogRevision: revision, artifactURL: item.downloadURL,
            contentDigest: item.contentDigest, expectedByteCount: item.byteCount,
            operatingSystems: item.operatingSystems, feedOrder: 0)
        let global = try SettingScope(installationID: f.base.installation)
        let needsConfirmation = mode == .confirm || mode == .decline || mode == .staleConsent
        let configRow = ConfigurationSetting(identity: .init(id: try .init("SET-029"), scope: global),
            value: SettingValue(boolean: needsConfirmation), businessOwner: .operations)
        configuration = try InstallMaterialConfiguration(snapshot: .init(
            id: .init(scope: global.identity, schemaVersion: 1, revision: before.operation.context.configurationRevision),
            scope: global, settings: [configRow, ConfigurationSetting(
                identity: .init(id: try .init("SET-048"), scope: global),
                value: try SettingValue(string: (mode == .customRemove ? M08AppExtensionCustomization.removeAll : .keepAll).rawValue),
                businessOwner: .artifacts)] + (try ["SET-051","SET-052"].map {
                ConfigurationSetting(identity: .init(id: try .init($0), scope: global),
                    value: SettingValue(boolean: false), businessOwner: .artifacts)
            })))
        acquisition = try release.select(for: target, at: f.clock.now())
        selection = try SelectionContext(scope: f.scope.scope, selectedApplications: [.catalog(key: source, releaseID: release.id)],
            configurationRevision: before.operation.context.configurationRevision, generations: f.scope.generations,
            interactionPolicy: .foreground, deadline: f.deadline)
        sourceRequest = try .init(release: release, target: target, selection: selection, operation: before.operation, journal: state)
    }

    func source() -> SourceBasedInstallation {
        SourceBasedInstallation(select: { [self] id, target in
            note("select")
            XCTAssertEqual(id, sourceRequest.release.id)
            return try sourceRequest.release.select(for: target, at: now())
        }, current: { [self] _ in
            if mode == .readerFailure { throw NSError(domain: "private-source-reader-sentinel", code: 7) }
            try await requireCurrent()
        }, pipeline: pipeline(), clock: self)
    }

    func pipeline() -> FullInstallation {
        let f = material
        return FullInstallation(configuration: configuration, permissionRead: { [self] subject in
                note("permissions")
                let original = try XCTUnwrap(lock.withLock { originalLease })
                let entitlements = try ProvisioningEntitlements(entries: mode == .permissionDecline
                    ? [.init(key: "private.fixture.permission", value: .boolean(true))] : [])
                let inspected = try PermissionReview.Inspection(metadata: .init(manifest: f.manifest, version: .init("1"), build: .init("1")),
                    lease: original.lease, targets: f.targets.map {
                        try .init(path: $0.path, entitlements: entitlements, privacyKeys: [])
                    })
                return .init(subject: subject, candidate: inspected,
                    declarations: try .init(release: sourceRequest.release, source: feed))
            }, permissionDecide: { [self] prompt in
                note("permission-decision")
                let q = prompt.request
                return .init(requestID: q.id, operationID: q.operationID, attemptID: q.attemptID,
                    generations: q.generations, choice: mode == .permissionDecline ? .reject : .approve)
            }, confirm: { [self] q, _, _ in
                note("confirm")
                return .init(requestID: q.id, operationID: q.operationID, attemptID: q.attemptID,
                    generations: q.generations, choice: mode == .decline ? .reject : .approve)
            }, current: { [self] _ in try await requireCurrent() },
            acquire: { [self] input in
                note("acquire")
                XCTAssertEqual(input, acquisition)
                let authorization = try FileScope(rootID: f.base.rootID, owner: .artifacts, operation: f.operation,
                    scope: f.scope.scope, generations: f.scope.generations, allowedActions: [.write, .rename, .read], deadline: f.deadline)
                let stage = try ProtectedFileStage(id: f.artifact.storageReferenceID, source: .artifact(f.artifact),
                    operation: f.operation, scope: f.scope.scope, generations: f.scope.generations,
                    digest: f.artifact.id.digest.digest, byteCount: f.artifact.byteCount, deadline: f.deadline)
                guard case .staged(let staged) = try await f.files.files(.stage(stage), authorization: authorization).outcome,
                      case .promoted(let file) = try await f.files.files(.promote(staged, expectedRevision: staged.revision),
                        authorization: authorization).outcome else { throw CocoaError(.fileWriteUnknown) }
                let request = try OriginalPayloadRequest(artifactID: f.artifact.id, byteCount: f.artifact.byteCount,
                    operation: f.operation, scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline)
                let expected = try await f.revision(store)
                _ = try await artifacts.rememberOriginal(f.artifact, file: file, request: request, expected: expected, batchID: UUID())
                let captured = try await artifacts.retainOriginal(request)
                let leased = try XCTUnwrap(captured)
                lock.withLock { originalLease = leased }
                return leased.lease
            }, inspect: { [self] _ in
                note("inspect")
                if mode == .badManifest { throw fixtureFailure(.integrityFailure) }
                let original = try XCTUnwrap(lock.withLock { originalLease })
                let inspected = try ArtifactOwnershipRecord(subject: .inspected(f.manifest, parent: f.artifact),
                    file: Self.file(original.resource))
                _ = try await artifacts.publish(inspected, operation: f.operation, expected: f.revision(store),
                    batchID: UUID(), deadline: f.deadline)
                return f.manifest
            }, prepare: { [self] request, original, manifest, approvals in
                note("prepare")
                let input = try await f.request(store, policy: mode == .customRemove ? .removeAll : .keepAll, sources: .new)
                let commands = try await f.commands(input)
                let result = try await f.acquire(store, input, commands: commands)
                if case .recoveryRequired(let r) = result {
                    print("M07 diagnostic", r.failure.domain, r.failure.code, r.failure.phase,
                        "attempts", r.attempted.count, "receipts", r.receipts.count,
                        "files", r.protectedFiles.count, "commit", r.commit != nil)
                }
                let prepared = try f.prepared(result)
                let keyScope = try Scope(installationID: f.base.installation, accountID: f.scope.accountID, teamID: f.scope.teamID)
                let key = SecretRef(id: UUID(), owner: .identities, purpose: .signingKey, scope: keyScope,
                    generations: f.selection.keyGenerations, protectionClass: .signingKey)
                let identity = try SigningLease(selection: f.selection, keyReference: key, operation: f.operation,
                    context: plan.context, deadline: f.deadline, issuedAt: now())
                var stage = try StageLease(id: UUID(), source: original.artifact, manifest: manifest,
                    operation: f.operation, context: plan.context, deadline: f.deadline, stageRevision: 1, issuedAt: now())
                var customization: ArtifactPlanDigest?
                if mode == .customName || mode == .customRemove {
                    let changed = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Data("private-custom-stage".utf8))))
                    let changes: [CustomizationChange] = mode == .customRemove
                        ? f.targets.dropFirst().map { .removeExtension($0.path) }
                        : [.setDisplayName(target: f.targets[0].path, value: "Private custom name")]
                    let proposal = try CustomizationPlan(operation: f.operation, manifest: manifest, revision: 1,
                        digest: .init(digest: changed), changes: changes)
                    let graph = mode == .customRemove ? manifest.targets.filter { $0.kind == .mainApplication } : manifest.targets
                    let output = try BundleManifest(id: .init(digest: changed),
                        artifactID: .init(digest: .init(digest: changed), kind: .init("customized-bundle")), revision: 2,
                        originalMainBundleID: manifest.originalMainBundleID, targets: graph, platform: manifest.platform,
                        expandedByteCount: manifest.expandedByteCount)
                    stage = try PreparedBundle(plan: proposal, stage: stage, outputManifest: output, stageRevision: 2).resultingStage
                    customization = proposal.digest
                }
                let signing = try SigningPlan(operation: f.operation, context: plan.context, originalArtifact: original.artifact,
                    manifest: manifest, artifactPlanDigest: .init(digest: f.digest), profileSet: prepared.profiles,
                    identitySelection: f.selection, customizationDigest: customization, enginePolicyRevision: 1)
                let context = DeviceRequestContext(operation: f.operation, scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline)
                let caps = try [DeviceCapability.artifactTransfer, .bundleInstall, .installedAppQuery].map {
                    try Self.capability($0, context: context, hash: f.digest)
                }
                let app = try AppPlan(command: .install, selection: request.selection, operationPlan: request.operation,
                    attemptID: f.operation.attemptID, expectedInstalledApplications: [], capabilitySnapshots: caps,
                    acquisition: request.acquisition, inputArtifact: original.artifact, manifest: manifest, signingPlan: signing,
                    provisionPlan: input.plan, profileSet: prepared.profiles,
                    profileValidation: .evaluate(prepared.profiles, against: input.plan.authorization, at: InstallMaterialFixture.wall),
                    approvals: approvals, issuedAt: now())
                if mode == .cancelAtPrepare { withUnsafeCurrentTask { $0?.cancel() } }
                return .init(plan: app, stage: stage, identity: identity, version: try .init(version: "1", build: "1"))
            }, sign: { [self] prepared in
                note("sign")
                let output = try ArtifactRef(id: .init(digest: .init(digest: f.digest), kind: .init("app")),
                    byteCount: 4, manifestID: f.manifest.id, storageReferenceID: UUID())
                let report = try verificationReport(output, failing: mode == .badSignature)
                let signed = try SigningArtifact(id: .init(recordID: .init(UUID()), contentDigest: .init(digest: f.digest)),
                    artifact: output, plan: XCTUnwrap(prepared.plan.signingPlan), verificationReport: report)
                if mode == .expiredAfterSign { move(f.deadline.instant.uptimeNanoseconds) }
                return signed
            }, verify: { [self] artifact, _ in note("verify"); return try verificationReport(artifact, failing: mode == .badVerify) },
            package: { [self] prepared, signed in
                note("package")
                let lease = try ArtifactLease(id: UUID(), artifact: signed.artifact, operation: f.operation,
                    scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline, issuedAt: now())
                let scope = try SettingScope(installationID: f.base.installation)
                let config = try await M08Settings.loadGlobalConfiguration(from: configuration,
                    expectedScope: scope, expectedRevision: plan.context.configurationRevision)
                let packager = IpaRepackagingAndExport(clock: self, current: { _ in self.plan.context },
                    openWriter: { _, _, _ in throw CocoaError(.featureUnsupported) },
                    handoff: { _, _, _ in throw CocoaError(.featureUnsupported) })
                return try await packager.prepare(signed, input: lease, plan: XCTUnwrap(prepared.plan.signingPlan),
                    configuration: .init(configuration: config), width: .zip32, archive: .init(), verification: verification)
            }, upload: { [self] request, resources in try await upload(request, resources: resources) },
            deviceCurrent: { [self] state, command, lease in
                let current = try await repository.recoverySnapshot(f.operation.operationID, scope: f.scope.scope,
                    generations: f.scope.generations, deadline: f.deadline)
                guard current == state, command.target == f.installed.deviceID, lease.operation == f.operation else {
                    throw fixtureFailure(.staleGeneration)
                }
            }, perform: { [self] command, lease, intent in
                try await perform(command, lease: lease, intent: intent)
            }, readback: { [self] state, receipt, resources in try readback(state, receipt: receipt, resources: resources) },
            persist: { [self] command in
                if mode == .journalFailure { await store.armFaultForTesting(.saveFailedBeforeCommit) }
                return try await repository.persist(command, recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            }, publish: { [self] event, installed, _ in
                note("publish")
                if mode == .rollback { await store.armFaultForTesting(.failAfterOutboxWrite) }
                if mode == .unknownCommit { await store.armFaultForTesting(.unknownAfterSave) }
                let original = try XCTUnwrap(lock.withLock { originalLease })
                let hold = InstalledArtifactHold(ownerKey: .manifest(f.manifest.id), artifactID: f.artifact.id,
                    manifestID: f.manifest.id, file: try Self.file(original.resource))
                return try await repository.commitOutcome(event, installedState: installed, holds: [hold],
                    recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            }, drain: { [self] _ in note("drain") },
            release: { [self] _, _ in
                note("release-borrows")
                if let original = lock.withLock({ originalLease }) { await artifacts.releaseOriginal(original) }
                if mode == .cleanup { throw CocoaError(.fileWriteUnknown) }
            }, verification: verification, clock: self, date: { InstallMaterialFixture.wall })
    }

    func requireCurrent() async throws {
        if mode == .removedAfterDownload && events.contains("acquire") { throw fixtureFailure(.unavailable) }
        if mode == .staleAfterPrepare && events.contains("prepare") { throw fixtureFailure(.staleGeneration) }
        if mode == .staleAfterUpload && events.contains("upload") { throw fixtureFailure(.staleGeneration) }
        if mode == .staleConsent && events.contains("confirm") { throw fixtureFailure(.staleGeneration) }
        let current = try await repository.recoverySnapshot(material.operation.operationID, scope: material.scope.scope,
            generations: material.scope.generations, deadline: material.deadline)
        guard current.plan == plan, current.attemptID == material.operation.attemptID,
              current.state == .running, !current.cancellationRequested else { throw fixtureFailure(.staleGeneration) }
    }

    func verificationReport(_ artifact: ArtifactRef, failing: Bool = false) throws -> VerificationReport {
        try .init(artifact: artifact, policy: verification, findings: verification.requiredDimensions.map {
            try .init(dimension: $0, status: failing ? .failed : .passed,
                evidence: failing ? nil : .init(level: .cryptographicallyVerified),
                failureCode: failing ? .integrityFailure : nil)
        })
    }

    func upload(_ request: FullInstallation.Request, resources: FullInstallation.Resources) async throws -> FullInstallation.Transfer {
        note("upload")
        let f = material
        let package = try XCTUnwrap(resources.packaged)
        let payload = FullInstallation.payload(package)
        let context = DeviceRequestContext(operation: f.operation, scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline)
        let lease = try Self.lease(.bundleInstall, context: context, hash: f.digest)
        let name = try DeviceStagingName(f.operation.operationID.rawValue.uuidString + "-" + f.operation.attemptID.rawValue.uuidString + ".app")
        let transfer = DeviceCommand.transferArtifact(target: f.installed.deviceID, artifact: payload.artifact.id,
            remoteStagingName: name, expectedByteCount: payload.artifact.byteCount)
        let current = try await repository.recoverySnapshot(f.operation.operationID, scope: f.scope.scope,
            generations: f.scope.generations, deadline: f.deadline)
        var state = try await Self.advance(.effectIntended(intent(transfer, kind: .artifactWrite), at: now()), state: current, repo: repository)
        let upload = try XCTUnwrap(state.effects.last?.intent)
        state = try await Self.advance(.effectSubmitted(effectID: upload.effectID, attemptID: f.operation.attemptID, at: now()),
            state: state, repo: repository)
        let observed = Observation(id: .init(UUID()), operationID: f.operation.operationID, effectID: upload.effectID,
            scope: f.scope.scope, generations: f.scope.generations,
            serviceGeneration: .init(serviceID: .init("com.apple.afc"), generation: .init(rawValue: 3)),
            subjectIDs: upload.subjectIDs, observedAt: InstallMaterialFixture.wall,
            evidence: .init(level: .independentlyObserved, expectedDigest: payload.artifact.id.digest.digest,
                actualDigest: payload.artifact.id.digest.digest))
        state = try await Self.advance(.effectObserved(observed, attemptID: f.operation.attemptID), state: state, repo: repository)
        let command = DeviceCommand.installBundle(application: f.installed, artifact: payload.artifact.id,
            expectedPriorState: .absent, remoteStagingName: name, expectedByteCount: payload.artifact.byteCount,
            desiredVersion: try .init(version: mode == .wrongUpload ? "99" : "1", build: "1"))
        let effect = intent(command, kind: .deviceInstall)
        state = try await Self.advance(.effectIntended(effect, at: now()), state: state, repo: repository)
        return .init(command: command, lease: lease, effect: effect, journal: state)
    }

    func intent(_ command: DeviceCommand, kind: OperationEffectKind) -> EffectIntent {
        .init(operationID: material.operation.operationID, effectID: .init(UUID()), attemptID: material.operation.attemptID,
            planVersion: plan.version, kind: kind, scope: material.scope.scope, generations: material.scope.generations,
            subjectIDs: command.subjectIDs, desiredDigest: command.desiredDigest, priorDigest: command.expectedPriorDigest,
            deadline: material.deadline, requiresObservation: true)
    }

    func perform(_ command: DeviceCommand, lease: DeviceLease, intent: EffectIntent) async throws -> DeviceObservation {
        note("perform")
        let f = material
        let context = DeviceRequestContext(operation: f.operation, scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline)
        let selected = try CapabilityRequest(target: f.installed.deviceID, capability: command.requiredCapability,
            key: Self.capabilityKey(command.requiredCapability, hash: f.digest), context: context)
        let session = NativeSessionBinding(scope: f.scope.scope, id: UUID(), configuration: .init(
            scope: try .init(installationID: f.base.installation, deviceID: f.installed.deviceID),
            schemaVersion: 1, revision: plan.context.configurationRevision), route: .usb, endpoint: nil,
            routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: f.digest)
        let state = try await repository.recoverySnapshot(f.operation.operationID, scope: f.scope.scope,
            generations: f.scope.generations, deadline: f.deadline)
        let binding = IDeviceCommandBinding(request: selected, lease: lease, session: session, command: command,
            submitted: try XCTUnwrap(state.effects.last))
        let staged = try XCTUnwrap(state.effects.first { $0.intent.kind == .artifactWrite })
        guard case .installBundle(_, let artifact, _, let name, let size, _) = command else { throw fixtureFailure(.invalidInput) }
        let stageCommand = DeviceCommand.transferArtifact(target: f.installed.deviceID, artifact: artifact,
            remoteStagingName: name, expectedByteCount: size)
        let native = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
            serviceGeneration: lease.serviceGeneration, session: session)
        let proxy = IDeviceCommands.Proxy { [self] _, _ in
            note("proxy")
            return mode == .lost ? .lost : .complete
        }
        let opened = await NativeHandleOwner.acquire(context: native, executor: try NativeBlockingExecutor(deviceID: lease.target),
            deadline: f.deadline, clock: self, allocator: .init(allocate: { .success(proxy) },
                release: { _ in self.note("close-native"); return nil }))
        guard case .acquired(let handle) = opened else { throw fixtureFailure(.unavailable) }
        let port = IDeviceCommands(binding: binding, current: { binding }, clock: self, date: { InstallMaterialFixture.wall })
        do {
            let result = try await port.perform(proxy: handle, stage: .init(transfer: stageCommand, effect: staged, session: session)) { [self] _ in
                note("lookup")
                move(now().uptimeNanoseconds + 1)
                let selection = try IDeviceQuerySelection(request: context,
                    lease: Self.lease(.installedAppQuery, context: context, hash: f.digest), session: session)
                let apps = try [InstalledApplicationSnapshot(key: f.installed, version: "1", build: "1",
                    evidence: .init(level: .independentlyObserved))]
                let subjects: [EvidenceSubjectID] = [.device(f.installed.deviceID), .installedApplication(f.installed)]
                let observed = try DeviceQueryObservation(id: .init(UUID()), operation: f.operation, scope: f.scope.scope,
                    generations: f.scope.generations, observedAt: now(), subjectIDs: subjects, value: .installedApplications(apps),
                    evidence: .init(level: .independentlyObserved))
                return (selection, try DeviceObservation(result: .query(observed), observedSubjects: subjects,
                    backendCode: nil, evidence: .readBackVerified))
            }
            _ = await handle.close()
            return result
        } catch { _ = await handle.close(); throw error }
    }

    func readback(_ state: OperationSnapshot, receipt: EffectReceipt, resources: FullInstallation.Resources) throws -> InstallationProxyCompletion.Readback {
        note("observe")
        let f = material
        let prepared = try XCTUnwrap(resources.prepared)
        let profiles = try XCTUnwrap(prepared.plan.profileSet)
        let kept = f.targets.filter { profiles.profile(for: $0.path) != nil }
        let bindings = try kept.map { target in
            let profile = try XCTUnwrap(profiles.profile(for: target.path))
            return try InstalledProfileBinding(scope: f.scope, application: f.installed, device: f.device.identifier,
                target: target, profileID: profile.profileID, profileUUID: mode == .badProfileUUID ? UUID() : profile.profileUUID, identity: f.selection,
                certificateID: f.selection.signingKey.certificateID, revision: .init(rawValue: 1))
        }
        let extensions = try kept.dropFirst().map {
            try InstalledExtensionRecord(path: $0.path, parentPath: f.targets[0].path, originalBundleID: $0.originalBundleID,
                effectiveBundleID: $0.effectiveBundleID, profileID: profiles.profile(for: $0.path)?.profileID)
        }
        let record = try InstalledApplicationRecord(installedApplicationID: installedID, key: f.installed,
            revision: .init(rawValue: 1), scope: f.scope.scope, mainBundlePath: f.targets[0].path,
            originalMainBundleID: f.manifest.originalMainBundleID, extensions: extensions, releaseID: acquisition.releaseID,
            artifactID: f.artifact.id, manifestID: f.manifest.id,
            signer: .init(identityID: f.selection.identityID, signingKey: f.selection.signingKey),
            profileBindings: bindings, version: mode == .badInstalledRecord ? "99" : "1", build: "1",
            installedAt: InstallMaterialFixture.wall,
            expiresAt: mode == .badExpiry ? InstallMaterialFixture.wall.addingTimeInterval(1) : profiles.profile(for: f.targets[0].path)?.expiresAt,
            activity: .active, evidence: .init(level: .independentlyObserved))
        let observed = Observation(id: .init(UUID()), operationID: state.operationID, effectID: receipt.effectID,
            scope: state.scope, generations: state.generations, serviceGeneration: receipt.serviceGeneration,
            subjectIDs: receipt.subjectIDs, observedAt: InstallMaterialFixture.wall,
            evidence: .init(level: .independentlyObserved, expectedDigest: receipt.evidence.expectedDigest,
                actualDigest: resources.signed?.artifact.id.digest.digest))
        return .init(observation: observed, installed: try .init(operationID: state.operationID, scope: state.scope,
            generations: state.generations, key: record.key, presence: .present, currentRecord: record,
            lastKnownGoodRecord: nil, observedAt: InstallMaterialFixture.wall, evidence: .init(level: .independentlyObserved)),
            outcomeDigest: material.digest)
    }

    func record() async throws -> InstalledApplicationRecord? {
        try await repository.record(installedID, scope: material.scope.scope, generations: material.scope.generations, deadline: material.deadline)
    }

    func fixtureFailure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .acquiring,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }

    static func file(_ resource: RecoveryResource) throws -> ProtectedFileReference {
        guard case .file(let file) = resource.reference else { throw CocoaError(.fileReadUnknown) }
        return file
    }

    static func capabilityKey(_ kind: DeviceCapability, hash: ByStoreDomain.SHA256Digest) throws -> CapabilityKey {
        try .init(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash, osBuild: "fixture",
            deviceFamily: "phone", protocolKind: .lockdown, route: .usb,
            service: .init(kind == .artifactTransfer ? "com.apple.afc" : "com.apple.mobile.installation_proxy"), featureVariant: "fixture")
    }

    static func capability(_ kind: DeviceCapability, context: DeviceRequestContext, hash: ByStoreDomain.SHA256Digest) throws -> CapabilitySnapshot {
        try .init(target: XCTUnwrap(context.scope.deviceID), capability: kind, key: capabilityKey(kind, hash: hash),
            status: .qualified(.init(UUID())), generations: context.generations, observedAt: .init(uptimeNanoseconds: 1),
            expiresAt: context.deadline.instant)
    }

    static func lease(_ kind: DeviceCapability, context: DeviceRequestContext, hash: ByStoreDomain.SHA256Digest) throws -> DeviceLease {
        let key = try capabilityKey(kind, hash: hash)
        return try .init(id: UUID(), request: .init(target: XCTUnwrap(context.scope.deviceID), capability: kind, key: key, context: context),
            capability: capability(kind, context: context, hash: hash),
            serviceGeneration: .init(serviceID: key.service, generation: .init(rawValue: 4)),
            expiresAt: context.deadline.instant, now: .init(uptimeNanoseconds: 1))
    }

    static func advance(_ payload: OperationEventPayload, state: OperationSnapshot, repo: AppManagementRepository) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: state.operationID, attemptID: state.attemptID, expectedRevision: state.revision, payload: payload)
        let next = try OperationReducer().reduce(state, event)
        _ = try await repo.persist(.transition(before: state, event: event, committedSnapshot: next),
            recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
        return next
    }

    static func start(_ plan: OperationPlan, _ op: OperationIdentity, f: InstallMaterialFixture, repo: AppManagementRepository) async throws -> OperationSnapshot {
        let initial = try OperationSnapshot(plan: plan, attemptID: op.attemptID)
        _ = try await repo.persist(.admit(plan: plan, initialSnapshot: initial), recovery: .init(operationResources: .resourceFree))
        let queued = try await advance(.transition(to: .queued, evidence: .planAdmitted(.init(requestID: plan.requestID,
            version: plan.version, disposition: .accepted, at: f.clock.now()))), state: initial, repo: repo)
        return try await advance(.transition(to: .running, evidence: .readiness(.init(dependencies: .satisfied,
            conflictLock: .satisfied, preconditions: .satisfied, currentGenerations: f.scope.generations, at: f.clock.now()))),
            state: queued, repo: repo)
    }
}

private struct InstallMaterialFixture: Sendable {
    enum Sources { case new, retained, shared }
    enum BadProfile: CaseIterable, Sendable { case device, certificate, expiry, trust }

    static let sourceID = SourceID(UUID(uuidString: "CA72F33D-40CB-447C-AF8F-3047E228C4C8")!)
    static let originalBytes = Data("private-original-installation-input".utf8)
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let base: ArtifactRepositoryFixture
    let scope: AccountTeamScope
    let operation: OperationIdentity
    let session: SessionLease
    let reading: SessionLease
    let writing: SessionLease
    let schema: StoreSchema
    let peer: InstallMaterialPeer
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
                               device: .init(rawValue: 1), pairing: .init(rawValue: 1)))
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

        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Self.originalBytes)))
        self.digest = digest
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")), byteCount: UInt64(Self.originalBytes.count),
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

        var sources: [ArtifactID: Data] = [artifact.id: Self.originalBytes]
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
            sourceAccess: InstallMaterialSources(bytes: sources), clock: base.clock)
        peer = InstallMaterialPeer(clock: base.clock, apps: appIDs, device: device, certificate: certificate,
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
            let global = try await M08Settings.loadGlobalConfiguration(from: InstallMaterialConfiguration(snapshot: configuration),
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
            createdAt: wall.addingTimeInterval(-20), expiresAt: wall.addingTimeInterval(rejection == .expiry ? -1 : (target.kind == .application ? 600 : (target.path.rawValue.contains("First") ? 200 : 400))),
            certificateIDs: [rejection == .certificate ? .init(digest: other) : signer.signingKey.certificateID],
            deviceIdentifiers: rejection == .device ? [] : [device], appGroups: target.appGroups,
            capabilities: target.capabilities.filter(\.enabled).map(\.identifier), entitlements: target.entitlements,
            signatureTrust: trusted ? .cryptographicallyVerified : .unverified,
            trustEvidence: trusted ? .init(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: wall) : nil)
    }
}

private struct InstallMaterialConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { snapshot }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.featureUnsupported) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
}

private struct InstallMaterialSources: ProtectedFileSourceAccess {
    let bytes: [ArtifactID: Data]
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source, let data = bytes[artifact.id] else { throw CocoaError(.fileReadNoSuchFile) }
        try data.withUnsafeBytes(body)
    }
}

private struct InstallExpiredClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 20_000_000_000) }
}

private final class InstallMaterialPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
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
        let now = InstallMaterialFixture.wall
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
