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
