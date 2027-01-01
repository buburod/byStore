@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTOPS0013Tests: XCTestCase {
    func testRetainedOriginalAndSavedOverridesProduceAnExplicitFullResign() async throws {
        try await withSourcePipeline(kind: .fullResign) { f in
            let before = try XCTUnwrap(f.before)
            let customization = try savedCustomization(f)
            let request = try FullResign.Request(installed: before, installation: f.installation(customization: customization))
            let result = try await FullResign(pipeline: f.pipeline()).execute(request)
            guard case .installed(_, let state, let resources, let cleanup) = result else { return XCTFail() }
            XCTAssertNil(cleanup)
            let record = try XCTUnwrap(state.currentRecord)
            XCTAssertEqual(record.installedApplicationID, before.installedApplicationID)
            XCTAssertEqual(record.revision.rawValue, before.revision.rawValue + 1)
            XCTAssertEqual(record.artifactID, before.artifactID)
            XCTAssertEqual(record.manifestID, before.manifestID)
            XCTAssertEqual(record.installedAt, before.installedAt)
            XCTAssertNotEqual(record.signer, before.signer)
            XCTAssertEqual(resources.prepared?.plan.command, .fullResign)
            XCTAssertEqual(resources.prepared?.plan.signingPlan?.customizationDigest, customization.digest)
            XCTAssertEqual(resources.prepared?.stage.appliedCustomizationDigest, customization.digest)
            XCTAssertTrue(customization.changes.contains { if case .applyPropertyList = $0 { return true };return false })
            let saved = try await f.record();XCTAssertEqual(saved, record)
        }
    }

    func testARefreshOrNewInstallCannotBeReinterpretedAsFullResign() async throws {
        try await withSourcePipeline { f in
            _ = try await f.source().execute(f.sourceRequest)
            let stored = try await f.record()
            let before = try XCTUnwrap(stored)
            XCTAssertThrowsError(try FullResign.Request(installed: before, installation: f.installation()))
        }
    }

    func testAnExplicitEmptyRetainedPlanPreservesAbsentOverrideSemantics() async throws {
        try await withSourcePipeline(kind:.fullResign) { f in
            let m=f.material
            let stage=try StageLease(id:UUID(),source:m.artifact,manifest:m.manifest,operation:m.operation,
                context:f.plan.context,deadline:m.deadline,stageRevision:1,issuedAt:f.now())
            let empty=try InfoPlistCustomization.plan(stage:stage,manifest:m.manifest,context:f.plan.context,
                saved:nil,edited:nil,revision:1,at:f.now())
            XCTAssertTrue(empty.changes.isEmpty)
            guard case .installed(_,_,let resources,_)=try await execute(f,customization:empty) else{return XCTFail()}
            XCTAssertEqual(resources.prepared?.stage.appliedCustomizationDigest,empty.digest)
            XCTAssertEqual(resources.manifest,m.manifest)
        }
    }

    func testMissingOriginalStopsWithoutDownloadingOrInstallingAnotherPayload() async throws {
        try await withSourcePipeline(.originalUnavailable, kind: .fullResign) { f in
            guard case .recoveryRequired(let r) = try await execute(f) else { return XCTFail() }
            XCTAssertEqual(r.failure.code, .unavailable)
            XCTAssertFalse(f.events.contains("inspect"))
            XCTAssertFalse(f.events.contains("perform"))
            let stored=try await f.record(); XCTAssertEqual(stored,f.before)
        }
    }

    func testMissingOverridesCannotSilentlyUseCurrentDefaults() async throws {
        try await withSourcePipeline(kind: .fullResign) { f in
            XCTAssertThrowsError(try FullResign.Request(installed:XCTUnwrap(f.before),installation:f.installation())) {
                XCTAssertEqual(($0 as? Failure)?.code,.staleGeneration)
            }
            XCTAssertTrue(f.events.isEmpty)
        }
    }

    func testAnotherSlotRevisionCannotAuthorizeTheSameDeviceBundle() async throws {
        try await withSourcePipeline(kind: .fullResign) { f in
            let original=try f.installation(customization:savedCustomization(f))
            let other=try SelectionContext(scope:f.selection.scope,selectedApplications:[
                .installed(id:f.installedID,key:f.material.installed,revision:.init(rawValue:2))],
                configurationRevision:f.selection.configurationRevision,generations:f.selection.generations,
                interactionPolicy:f.selection.interactionPolicy,deadline:f.selection.deadline)
            let input=try FullInstallation.Request(command:.fullResign,selection:other,operation:f.plan,
                attempt:original.attempt,acquisition:f.acquisition,journal:f.initial,
                originalBundleID:original.originalBundleID,customization:original.customization)
            XCTAssertThrowsError(try FullResign.Request(installed:XCTUnwrap(f.before),installation:input))
            XCTAssertTrue(f.events.isEmpty)
        }
    }

    func testForeignOperationCannotSupplyRetainedOverrides() async throws {
        try await withSourcePipeline(kind: .fullResign) { f in
            let current=try savedCustomization(f)
            let wrong=try CustomizationPlan(operation:f.material.base.newOperation(),manifest:f.material.manifest,
                revision:current.revision,digest:current.digest,changes:current.changes)
            XCTAssertThrowsError(try f.installation(customization:wrong)) {
                XCTAssertEqual(($0 as? Failure)?.code,.staleGeneration)
            }
        }
    }

    func testOwnerMustApplyTheExactFrozenOverridesBeforeSigning() async throws {
        try await withSourcePipeline(.wrongCustomization,kind:.fullResign) { f in
            guard case .recoveryRequired(let r)=try await execute(f) else{return XCTFail()}
            XCTAssertEqual(r.failure.code,.staleGeneration)
            XCTAssertFalse(f.events.contains("sign"))
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    func testRetainedIconAndPropertyListChangesReachTheSameExclusiveStage() async throws {
        try await withSourcePipeline(kind:.fullResign) { f in
            let saved=try savedCustomization(f)
            let complete=try CustomizationPlan(operation:f.material.operation,manifest:f.material.manifest,revision:2,
                digest:.init(digest:ByStoreDomain.SHA256Digest(bytes:Data(SHA256.hash(data:Data("frozen-icon-and-plist-plan".utf8))))),changes:saved.changes + [
                    .replaceIcon(target:f.material.targets[0].path,contentDigest:f.material.digest)])
            guard case .installed(_,_,let resources,_)=try await execute(f,customization:complete) else{return XCTFail()}
            XCTAssertEqual(resources.prepared?.stage.appliedCustomizationDigest,complete.digest)
            XCTAssertEqual(resources.prepared?.plan.signingPlan?.profileBindings,
                resources.prepared?.plan.profileSet?.assignments.map { SigningProfileBinding(targetPath:$0.targetPath,profileID:$0.profile.profileID) })
        }
    }

    func testStaleFencesAfterPreparationAndUploadStopFurtherEffects() async throws {
        for mode in [SourcePipelineFixture.Mode.staleAfterPrepare,.staleAfterUpload] {
            try await withSourcePipeline(mode,kind:.fullResign) { f in
                guard case .recoveryRequired(let r)=try await execute(f) else{return XCTFail()}
                XCTAssertEqual(r.failure.code,.staleGeneration)
                XCTAssertFalse(f.events.contains("perform"))
                if mode == .staleAfterUpload {XCTAssertEqual(f.events.filter{$0=="drain"}.count,1)}
                let stored=try await f.record();XCTAssertEqual(stored,f.before)
            }
        }
    }

    func testCancellationBeforeAdmissionPreservesTheExistingIdentityAndOriginal() async throws {
        try await withSourcePipeline(kind:.fullResign) { f in
            let request=try FullResign.Request(installed:XCTUnwrap(f.before),installation:f.installation(customization:savedCustomization(f)))
            let task=Task {withUnsafeCurrentTask{$0?.cancel()};return try await FullResign(pipeline:f.pipeline()).execute(request)}
            guard case .recoveryRequired(let r)=try await task.value else{return XCTFail()}
            XCTAssertEqual(r.failure.code,.cancelled)
            XCTAssertFalse(f.events.contains("acquire"))
            let stored=try await f.record();XCTAssertEqual(stored,f.before)
        }
    }

    func testCancellationAndExpiryAfterOwnerSuspensionDoNotPublishPartialState() async throws {
        for mode in [SourcePipelineFixture.Mode.cancelAtPrepare,.expiredAfterSign] {
            try await withSourcePipeline(mode,kind:.fullResign) { f in
                let input=try FullResign.Request(installed:XCTUnwrap(f.before),installation:f.installation(customization:savedCustomization(f)))
                let worker=FullResign(pipeline:f.pipeline())
                let task=Task {try await worker.execute(input)}
                guard case .recoveryRequired(let r)=try await task.value else{return XCTFail()}
                XCTAssertEqual(r.failure.code,mode == .cancelAtPrepare ? .cancelled : .deadlineExceeded)
                XCTAssertNotNil(r.resources.original)
                XCTAssertFalse(f.events.contains("upload"))
                let stored=try await f.record();XCTAssertEqual(stored,f.before)
            }
        }
    }

    func testInvalidOriginalAndSignatureCannotReachTheDevice() async throws {
        for mode in [SourcePipelineFixture.Mode.badManifest,.badSignature,.badVerify] {
            try await withSourcePipeline(mode,kind:.fullResign) { f in
                guard case .recoveryRequired(let r)=try await execute(f) else{return XCTFail()}
                XCTAssertEqual(r.failure.code,.integrityFailure)
                XCTAssertFalse(f.events.contains("perform"))
                let stored=try await f.record();XCTAssertEqual(stored,f.before)
            }
        }
    }

    func testUnknownOutcomeRetainsOriginalAttemptAndForbidsAutomaticReplay() async throws {
        try await withSourcePipeline(.lost,kind:.fullResign) { f in
            let request=try FullResign.Request(installed:XCTUnwrap(f.before),installation:f.installation(customization:savedCustomization(f)))
            let worker=FullResign(pipeline:f.pipeline())
            guard case .recoveryRequired(let r)=try await worker.execute(request) else{return XCTFail()}
            XCTAssertEqual(r.request.identity,f.material.operation)
            XCTAssertNotNil(r.resources.original)
            XCTAssertEqual(r.failure.effectCertainty,.unknown)
            let events=f.events
            do{_=try await worker.execute(request);XCTFail()}catch let error as Failure{XCTAssertEqual(error.code,.unavailable)}
            XCTAssertEqual(f.events,events)
            let stored=try await f.record();XCTAssertEqual(stored,f.before)
        }
    }

    func testWrongInstalledReadbackPreservesLastGoodSignerAndProfiles() async throws {
        for mode in [SourcePipelineFixture.Mode.badInstalledRecord,.badExpiry,.badProfileUUID] {
            try await withSourcePipeline(mode,kind:.fullResign) { f in
                guard case .recoveryRequired=try await execute(f) else{return XCTFail()}
                XCTAssertFalse(f.events.contains("publish"))
                let stored=try await f.record();XCTAssertEqual(stored,f.before)
            }
        }
    }

    func testRollbackAndUnknownSaveRetainTheExactM17Publication() async throws {
        for mode in [SourcePipelineFixture.Mode.rollback,.unknownCommit] {
            try await withSourcePipeline(mode,kind:.fullResign) { f in
                guard case .recoveryRequired(let r)=try await execute(f) else{return XCTFail()}
                XCTAssertNotNil(r.installation?.publication)
                XCTAssertNotNil(r.resources.original)
                let stored=try await f.record()
                XCTAssertEqual(stored?.revision.rawValue,mode == .rollback ? 1 : 2)
            }
        }
    }

    func testCleanupFailureCannotReplaceConfirmedFullResign() async throws {
        try await withSourcePipeline(.cleanup,kind:.fullResign) { f in
            guard case .installed(_,let state,_,let cleanup)=try await execute(f) else{return XCTFail()}
            XCTAssertNotNil(cleanup)
            let stored=try await f.record();XCTAssertEqual(stored,state.currentRecord)
        }
    }

    func testDiagnosticsNeverRevealRetainedOverridesOrPrivateScope() async throws {
        try await withSourcePipeline(.badVerify,kind:.fullResign) { f in
            let input=try FullResign.Request(installed:XCTUnwrap(f.before),installation:f.installation(customization:savedCustomization(f)))
            guard case .recoveryRequired(let r)=try await FullResign(pipeline:f.pipeline()).execute(input) else{return XCTFail()}
            let text="\(input) \(String(reflecting:input)) \(r) \(String(reflecting:r)) \(r.failure) \(String(reflecting:r.failure))"
            for value in ["private-retained-name",f.material.scope.scope.accountID!.rawValue.uuidString,
                          f.material.scope.scope.teamID!.rawValue,f.material.installed.effectiveBundleID.rawValue] {
                XCTAssertFalse(text.contains(value))
            }
        }
    }

    private func execute(_ f:SourcePipelineFixture,customization:CustomizationPlan?=nil) async throws -> FullInstallation.Result {
        try await FullResign(pipeline:f.pipeline()).execute(.init(installed:XCTUnwrap(f.before),
            installation:f.installation(customization:customization ?? savedCustomization(f))))
    }

    private func savedCustomization(_ f: SourcePipelineFixture) throws -> CustomizationPlan {
        let m=f.material
        let scope=try SettingScope(installationID:m.base.installation,accountID:m.scope.accountID,
            teamID:m.scope.teamID,deviceID:m.installed.deviceID,appID:.installed(m.installed))
        let overrides=try m.targets.map {
            try M08PropertyListOverride(bundleIdentifier:$0.originalBundleID,
                values:["CFBundleDisplayName":.string("private-retained-name"),"PrivateFlag":.boolean(true)])
        }
        let saved=try M08ApplicationConfiguration(scope:scope,revision:.init(rawValue:1),propertyListOverrides:overrides)
        let stage=try StageLease(id:UUID(),source:m.artifact,manifest:m.manifest,operation:m.operation,
            context:f.plan.context,deadline:m.deadline,stageRevision:1,issuedAt:f.now())
        return try InfoPlistCustomization.plan(stage:stage,manifest:m.manifest,context:f.plan.context,
            saved:saved,edited:nil,revision:1,at:f.now())
    }
}
