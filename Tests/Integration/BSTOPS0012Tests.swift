@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0012Tests: XCTestCase {
    func testRetainedPayloadRebuildsTheSameSlotThroughTheFullSequenceWithTheCurrentSigner() async throws {
        try await withReinstall {f,input in
            guard case .installed(_,let state,let resources,let cleanup)=try await worker(f).execute(input) else{return XCTFail()}
            let before=try XCTUnwrap(f.before),after=try XCTUnwrap(state.currentRecord)
            XCTAssertNil(cleanup)
            XCTAssertEqual(after.installedApplicationID,before.installedApplicationID)
            XCTAssertEqual(after.artifactID,before.artifactID)
            XCTAssertEqual(after.manifestID,before.manifestID)
            XCTAssertEqual(after.installedAt,before.installedAt)
            XCTAssertEqual(after.revision.rawValue,before.revision.rawValue+1)
            XCTAssertNotEqual(after.signer,before.signer)
            XCTAssertEqual(resources.prepared?.plan.command,.reinstall)
            for effect in ["acquire","inspect","prepare","sign","verify","package","upload","perform","observe","publish"] {
                XCTAssertTrue(f.events.contains(effect),effect)
            }
            let saved=try await f.record();XCTAssertEqual(saved,after)
        }
    }

    func testChosenSourceIsFrozenByM09AndReviewedBeforeTheFullReinstall() async throws {
        try await withReinstall(choice:.source) {f,input in
            guard case .installed(_,let state,let resources,_)=try await worker(f).execute(input) else{return XCTFail()}
            XCTAssertTrue(f.events.contains("reselect"))
            XCTAssertTrue(f.events.contains("permissions"))
            XCTAssertEqual(state.currentRecord?.releaseID,f.catalogRelease.id)
            XCTAssertEqual(resources.prepared?.plan.acquisition,input.installation.acquisition)
            XCTAssertEqual(state.currentRecord?.key,f.before?.key)
        }
    }

    func testExplicitNewFileAndURLChoicesUseTheSameReinstallOwnerSequence() async throws {
        for source in [AcquisitionSource.localSelection(UUID()),.remote(URL(string:"https://example.invalid/new.ipa")!)] {
            try await withSourcePipeline(source:source,kind:.reinstall) {f in
                let input=try request(f,input:.newArchive)
                guard case .installed(_,let state,_,_)=try await worker(f).execute(input) else{return XCTFail()}
                XCTAssertEqual(state.currentRecord?.installedApplicationID,f.before?.installedApplicationID)
                XCTAssertNil(state.currentRecord?.releaseID)
                XCTAssertFalse(f.events.contains("reselect"))
            }
        }
    }

    func testMissingOriginalDoesNotSelectAnotherSourceOrArchive() async throws {
        try await withReinstall(.originalUnavailable) {f,input in
            guard case .recoveryRequired(let r)=try await worker(f).execute(input) else{return XCTFail()}
            XCTAssertEqual(r.failure.code,.unavailable)
            XCTAssertFalse(f.events.contains("reselect"))
            XCTAssertFalse(f.events.contains("prepare"))
            XCTAssertFalse(f.events.contains("perform"))
            let saved=try await f.record();XCTAssertEqual(saved,f.before)
        }
    }

    func testRetainedCacheUsesTheExistingOriginalPayloadBorrowAndLeavesItsHoldIntact() async throws {
        try await withReinstall {f,input in
            let m=f.material
            let lease=try OriginalPayloadRequest(artifactID:m.artifact.id,byteCount:m.artifact.byteCount,
                operation:m.operation,scope:m.scope.scope,generations:m.scope.generations,deadline:m.deadline)
            let result=try await OriginalPayloadCache(owner:f.artifacts,clock:f).withOriginal(lease) {_ in
                try await ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in try await f.requireCurrent()},clock:f).execute(input)
            }
            guard case .installed?=result else{return XCTFail()}
            let retained=try await f.artifacts.retainOriginal(lease)
            XCTAssertNotNil(retained)
            if let retained {await f.artifacts.releaseOriginal(retained)}
        }
    }

    func testOrdinaryInstallAndFullResignCannotMasqueradeAsReinstall() async throws {
        for kind in [OperationKind.install,.fullResign] {
            try await withSourcePipeline(kind:kind) {f in
                if let before=f.before {
                    XCTAssertThrowsError(try ReinstallFromCacheOrSource.Request(installed:before,
                        installation:f.installation(),input:.retainedPayload,at:f.now()))
                } else {
                    _=try await f.source().execute(f.sourceRequest)
                    let saved=try await f.record()
                    XCTAssertThrowsError(try ReinstallFromCacheOrSource.Request(installed:XCTUnwrap(saved),
                        installation:f.installation(),input:.newArchive,at:f.now()))
                }
            }
        }
    }

    func testStaleInstalledRevisionCannotAuthorizeTheSameBundle() async throws {
        try await withReinstall {f,input in
            let selection=try SelectionContext(scope:f.selection.scope,selectedApplications:[
                .installed(id:f.installedID,key:f.material.installed,revision:.init(rawValue:9))],
                configurationRevision:f.selection.configurationRevision,generations:f.selection.generations,
                interactionPolicy:f.selection.interactionPolicy,deadline:f.selection.deadline)
            let other=try FullInstallation.Request(command:.reinstall,selection:selection,operation:f.plan,
                attempt:f.material.operation.attemptID,acquisition:f.acquisition,journal:f.initial,
                originalBundleID:f.material.manifest.originalMainBundleID)
            XCTAssertThrowsError(try ReinstallFromCacheOrSource.Request(installed:input.installed,installation:other,
                input:.retainedPayload,at:f.now()))
        }
    }

    func testAnotherInstallationCannotSupplyTheRetainedInstalledRecord() async throws {
        try await withReinstall {f,input in
            try await withSourcePipeline(kind:.reinstall) {other in
                XCTAssertThrowsError(try ReinstallFromCacheOrSource.Request(installed:XCTUnwrap(other.before),
                    installation:input.installation,input:.retainedPayload,at:f.now())) {
                    XCTAssertEqual(($0 as? Failure)?.code,.staleGeneration)
                }
            }
        }
    }

    func testSourceAcquisitionCannotBeRelabeledAsNewFileOrRetainedPayload() async throws {
        try await withReinstall(choice:.source) {f,input in
            for choice in [ReinstallFromCacheOrSource.Input.retainedPayload,.newArchive] {
                XCTAssertThrowsError(try ReinstallFromCacheOrSource.Request(installed:input.installed,
                    installation:input.installation,input:choice,at:f.now()))
            }
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testConflictingSourceSelectionKeepsUnknownContextAndDoesNotAcquire() async throws {
        try await withReinstall(choice:.source) {f,input in
            let a=f.acquisition
            let other=try AcquisitionSpec(download:a.download,operation:a.operation,scope:a.scope,generations:a.generations,
                source:a.source,expectedDigest:a.expectedDigest,expectedByteCount:a.expectedByteCount,
                releaseID:.init(UUID()),deadline:a.deadline)
            let flow=ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in try await f.requireCurrent()},
                select:{_,_ in other},clock:f)
            do{_=try await flow.execute(input);XCTFail()}catch let error as Failure {
                XCTAssertEqual(error.code,.unknownOutcome)
                XCTAssertEqual(error.effectCertainty,.unknown)
                XCTAssertEqual(error.scope,input.installed.scope)
            }
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testForegroundConfirmationStaysBoundToTheExactReinstall() async throws {
        try await withReinstall(.confirm) {f,input in
            guard case .installed(_,_,let resources,_)=try await worker(f).execute(input) else{return XCTFail()}
            XCTAssertEqual(resources.approvals.count,1)
            XCTAssertEqual(resources.approvals[0].request.operationID,input.installation.identity.operationID)
            XCTAssertEqual(resources.prepared?.plan.approvals,resources.approvals)
        }
    }

    func testHeadlessRequiredDecisionDoesNotProvisionOrReinstall() async throws {
        try await withSourcePipeline(interaction:.backgroundReadOnly,kind:.reinstall) {f in
            let input=try request(f,input:.retainedPayload)
            guard case .recoveryRequired(let r)=try await worker(f).execute(input) else{return XCTFail()}
            XCTAssertEqual(r.failure.phase,.awaitingDecision)
            XCTAssertEqual(r.failure.classification.retry,.userAction)
            XCTAssertFalse(f.events.contains("prepare"))
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    func testSourcePermissionRejectionDoesNotProvisionOrReinstall() async throws {
        try await withReinstall(.permissionDecline,choice:.source) {f,input in
            guard case .recoveryRequired(let r)=try await worker(f).execute(input) else{return XCTFail()}
            XCTAssertEqual(r.failure.code,.userRejected)
            XCTAssertFalse(f.events.contains("prepare"))
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    func testMissingSourceOwnerDoesNotAcquireBytes() async throws {
        try await withReinstall(choice:.source) {f,input in
            let flow=ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in try await f.requireCurrent()},clock:f)
            do{_=try await flow.execute(input);XCTFail()}catch let error as Failure{XCTAssertEqual(error.code,.unavailable)}
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testSourceSelectionUncertaintyIsRetainedAndRedactedWithoutFallback() async throws {
        try await withReinstall(choice:.source) {f,input in
            let flow=ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in try await f.requireCurrent()},
                select:{_,_ in throw NSError(domain:"private-reinstall-source-sentinel",code:77)},clock:f)
            do{_=try await flow.execute(input);XCTFail()}catch let error as Failure {
                XCTAssertEqual(error.code,.unknownOutcome)
                XCTAssertEqual(error.effectCertainty,.unknown)
                XCTAssertEqual(error.operationID,input.installation.identity.operationID)
                XCTAssertFalse("\(error) \(String(reflecting:error))".contains("private-reinstall-source-sentinel"))
            }
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testStaleOwnerFencePreventsSourceSelectionAndDeviceEffects() async throws {
        try await withReinstall(choice:.source) {f,input in
            let flow=ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in throw f.fixtureFailure(.staleGeneration)},
                select:{_,_ in XCTFail();return f.acquisition},clock:f)
            do{_=try await flow.execute(input);XCTFail()}catch let error as Failure{XCTAssertEqual(error.code,.staleGeneration)}
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testGenerationChangeAfterSourceReceiptRetainsTheConfirmedSelectionWithoutAcquisition() async throws {
        try await withReinstall(choice:.source) {f,input in
            let flow=ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in
                if f.events.contains("selected") {throw f.fixtureFailure(.staleGeneration)}
                try await f.requireCurrent()
            },select:{_,_ in f.note("selected");return f.acquisition},clock:f)
            do{_=try await flow.execute(input);XCTFail()}catch let error as Failure {
                XCTAssertEqual(error.code,.staleGeneration)
                XCTAssertEqual(error.effectCertainty,.confirmed)
                XCTAssertEqual(error.classification.recoveryAction,.reconcileEffect)
            }
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testCancellationBeforeSourceReadAndAfterItsAwaitPreventsAcquisition() async throws {
        for after in [false,true] {
            try await withReinstall(choice:.source) {f,input in
                let flow=ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in try await f.requireCurrent()},select:{_,_ in
                    XCTAssertTrue(after)
                    withUnsafeCurrentTask{$0?.cancel()};return f.acquisition
                },clock:f)
                let task=Task {
                    if !after {withUnsafeCurrentTask{$0?.cancel()}}
                    return try await flow.execute(input)
                }
                do{_=try await task.value;XCTFail()}catch let error as Failure {
                    XCTAssertEqual(error.code,.cancelled)
                    XCTAssertEqual(error.effectCertainty,after ? .confirmed : .cancelled)
                }
                XCTAssertFalse(f.events.contains("acquire"))
            }
        }
    }

    func testDeadlineAfterSourceSelectionPreventsAcquisition() async throws {
        try await withReinstall(choice:.source) {f,input in
            let flow=ReinstallFromCacheOrSource(pipeline:f.pipeline(),current:{_ in try await f.requireCurrent()},select:{_,_ in
                f.move(f.material.deadline.instant.uptimeNanoseconds);return f.acquisition
            },clock:f)
            do{_=try await flow.execute(input);XCTFail()}catch let error as Failure {
                XCTAssertEqual(error.code,.deadlineExceeded)
                XCTAssertEqual(error.effectCertainty,.confirmed)
            }
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testStalePreparationAndUploadPreserveTheOriginalInstalledState() async throws {
        for mode in [SourcePipelineFixture.Mode.staleAfterPrepare,.staleAfterUpload] {
            try await withReinstall(mode) {f,input in
                guard case .recoveryRequired(let r)=try await worker(f).execute(input) else{return XCTFail()}
                XCTAssertEqual(r.failure.code,.staleGeneration)
                XCTAssertFalse(f.events.contains("perform"))
                let saved=try await f.record();XCTAssertEqual(saved,f.before)
            }
        }
    }

    func testCancellationAndExpiryWithinTheFullSequenceKeepLastGood() async throws {
        for mode in [SourcePipelineFixture.Mode.cancelAtPrepare,.expiredAfterSign] {
            try await withReinstall(mode) {f,input in
                let flow=worker(f)
                let task=Task{try await flow.execute(input)}
                guard case .recoveryRequired(let r)=try await task.value else{return XCTFail()}
                XCTAssertEqual(r.failure.code,mode == .cancelAtPrepare ? .cancelled : .deadlineExceeded)
                XCTAssertFalse(f.events.contains("upload"))
                let saved=try await f.record();XCTAssertEqual(saved,f.before)
            }
        }
    }

    func testBadManifestAndFailedVerificationCannotReplaceTheInstalledApp() async throws {
        for mode in [SourcePipelineFixture.Mode.badManifest,.badSignature,.badVerify] {
            try await withReinstall(mode) {f,input in
                guard case .recoveryRequired(let r)=try await worker(f).execute(input) else{return XCTFail()}
                XCTAssertEqual(r.failure.code,.integrityFailure)
                XCTAssertFalse(f.events.contains("perform"))
                let saved=try await f.record();XCTAssertEqual(saved,f.before)
            }
        }
    }

    func testUnknownDeviceOutcomeRetainsOneAttemptAndNeverSelectsAnotherInput() async throws {
        try await withReinstall(.lost) {f,input in
            let flow=worker(f)
            guard case .recoveryRequired(let r)=try await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(r.failure.effectCertainty,.unknown)
            XCTAssertNotNil(r.resources.original)
            XCTAssertEqual(r.request.identity,f.material.operation)
            let calls=f.events
            do{_=try await flow.execute(input);XCTFail()}catch let error as Failure{XCTAssertEqual(error.code,.unavailable)}
            XCTAssertEqual(calls,f.events)
        }
    }

    func testMisattributedReadbackCannotPublishAReplacement() async throws {
        for mode in [SourcePipelineFixture.Mode.badInstalledRecord,.badExpiry,.badProfileUUID] {
            try await withReinstall(mode) {f,input in
                guard case .recoveryRequired=try await worker(f).execute(input) else{return XCTFail()}
                XCTAssertFalse(f.events.contains("publish"))
                let saved=try await f.record();XCTAssertEqual(saved,f.before)
            }
        }
    }

    func testRollbackAndUnknownSaveKeepTheExactRecoveryPublication() async throws {
        for mode in [SourcePipelineFixture.Mode.rollback,.unknownCommit] {
            try await withReinstall(mode) {f,input in
                guard case .recoveryRequired(let r)=try await worker(f).execute(input) else{return XCTFail()}
                XCTAssertNotNil(r.installation?.publication)
                let saved=try await f.record();XCTAssertEqual(saved?.revision.rawValue,mode == .rollback ? 1 : 2)
            }
        }
    }

    func testCleanupFailureDoesNotEraseAConfirmedReinstall() async throws {
        try await withReinstall(.cleanup) {f,input in
            guard case .installed(_,let state,_,let cleanup)=try await worker(f).execute(input) else{return XCTFail()}
            XCTAssertNotNil(cleanup)
            let saved=try await f.record();XCTAssertEqual(saved,state.currentRecord)
        }
    }

    func testRequestsAndActualFailuresRedactCacheAndSourceIdentities() async throws {
        for choice in [ReinstallChoice.retained,.source] {
        try await withReinstall(.badVerify,choice:choice) {f,input in
            guard case .recoveryRequired(let r)=try await worker(f).execute(input) else{return XCTFail()}
            let text="\(input) \(String(reflecting:input)) \(r) \(String(reflecting:r.failure))"
            for value in [input.installed.key.effectiveBundleID.rawValue,input.installed.scope.accountID!.rawValue.uuidString,
                          input.installed.scope.teamID!.rawValue,f.catalogRelease.artifactURL.absoluteString] {
                XCTAssertFalse(text.contains(value))
            }
        }
        }
    }

    private func worker(_ f:SourcePipelineFixture) -> ReinstallFromCacheOrSource {
        .init(pipeline:f.pipeline(),current:{_ in try await f.requireCurrent()},select:{id,target in
            f.note("reselect")
            XCTAssertEqual(id,f.catalogRelease.id)
            return try f.catalogRelease.select(for:target,at:f.now())
        },clock:f)
    }
}

private enum ReinstallChoice {case retained,source,new}
private func withReinstall(_ mode:SourcePipelineFixture.Mode = .success,choice:ReinstallChoice = .retained,
    _ body:(SourcePipelineFixture,ReinstallFromCacheOrSource.Request) async throws -> Void) async throws {
    try await withSourcePipeline(mode,kind:.reinstall,useCatalogRelease:choice == .source) {f in
        let input:ReinstallFromCacheOrSource.Input
        switch choice {
        case .retained: input = .retainedPayload
        case .source: input = .source(f.catalogRelease,f.catalogTarget)
        case .new: input = .newArchive
        }
        try await body(f,request(f,input:input))
    }
}
private func request(_ f:SourcePipelineFixture,input:ReinstallFromCacheOrSource.Input) throws -> ReinstallFromCacheOrSource.Request {
    let full=try FullInstallation.Request(command:.reinstall,selection:f.selection,operation:f.plan,
        attempt:f.material.operation.attemptID,acquisition:f.acquisition,journal:f.initial,
        originalBundleID:f.material.manifest.originalMainBundleID)
    return try .init(installed:XCTUnwrap(f.before),installation:full,input:input,at:f.now())
}
