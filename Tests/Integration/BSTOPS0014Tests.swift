@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0014Tests:XCTestCase {
    func testDurableHandoffPrecedesReplacementAndOldProcessCannotPublishSuccess() async throws {
        try await withSelfReplacement {s in
            let outcome=try await s.workflow().execute(s.request)
            guard case .pending(let stored,let result)=outcome else{return XCTFail()}
            if case .recoveryRequired(let r)=result {XCTAssertEqual(r.failure.code,.unavailable)}
            let bound=try XCTUnwrap(stored)
            XCTAssertTrue(s.events.contains("bound"))
            XCTAssertTrue(s.events.contains("suspend"))
            XCTAssertTrue(s.f.events.contains("perform"))
            XCTAssertFalse(s.f.events.contains("observe"))
            XCTAssertFalse(s.f.events.contains("publish"))
            let before=try await s.f.record();XCTAssertEqual(before,s.f.before)
            XCTAssertEqual(bound.file.key.partition.family,.selfUpdateHandoff)
        }
    }

    func testNewLaunchReconcilesThroughExistingReadOnlyRecoveryAndM17Commit() async throws {
        try await withSelfReplacement {s in
            _=try await s.workflow().execute(s.request)
            try await s.f.store.close()
            guard case .ready=try await s.f.store.open(s.f.material.schema) else{return XCTFail()}
            try s.newLaunch()
            let flow=s.workflow()
            let outcome=try await flow.reconcile(s.f.material.operation,scope:s.f.material.scope.scope,deadline:s.freshDeadline)
            guard case .reconciled(let stored,_)=outcome else{return XCTFail()}
            XCTAssertEqual(stored.snapshot.state,.succeeded)
            XCTAssertEqual(stored.record?.installedApplicationID,s.f.before?.installedApplicationID)
            XCTAssertEqual(s.f.events.filter{$0=="perform"}.count,1)
        }
    }
    func testPrecancelledExecutionDoesNotReadOwners() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow()
            let task=Task {withUnsafeCurrentTask{$0?.cancel()};return try await flow.execute(s.request)}
            do {_=try await task.value;XCTFail()} catch {
                XCTAssertEqual((error as? Failure)?.code,.cancelled)
            }
            XCTAssertFalse(s.events.contains("launch-read"))
            XCTAssertTrue(s.f.events.isEmpty)
        }
    }

    func testCurrentOwnerErrorIsTypedAndRedacted() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow(current:{throw NSError(domain:"private-self-owner-sentinel",code:77)})
            do {_=try await flow.execute(s.request);XCTFail()} catch {
                XCTAssertNotNil(error as? Failure)
                XCTAssertFalse(String(describing:error).contains("private-self-owner-sentinel"))
                XCTAssertFalse(String(reflecting:error).contains("private-self-owner-sentinel"))
            }
        }
    }

    func testRecoveryReaderErrorIsTypedAndRedacted() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow(reader:{_,_,_ in throw NSError(domain:"private-self-reader-sentinel",code:78)})
            do {_=try await flow.reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()} catch {
                XCTAssertNotNil(error as? Failure)
                XCTAssertFalse(String(describing:error).contains("private-self-reader-sentinel"))
                XCTAssertFalse(String(reflecting:error).contains("private-self-reader-sentinel"))
            }
            XCTAssertFalse(s.events.contains("observe-new-launch"))
        }
    }

    func testSharedWildcardProfileRetainsOnePhysicalReferenceForSeveralTargets() async throws {
        try await withSelfReplacement {s in
            let h=try await pinned(s).handoff
            XCTAssertGreaterThan(h.profiles.count,1)
            let first=try XCTUnwrap(h.profiles.first)
            let mapped=h.profiles.map{SelfFlow.Profile(path:$0.path,id:first.id,uuid:first.uuid)}
            let resource=try XCTUnwrap(h.references.profiles.first {if case .file(let file)=$0.reference{return file.digest==first.id.digest};return false})
            let r=SelfFlow.References(original:h.references.original,replacement:h.references.replacement,rollback:h.references.rollback,
                key:h.references.key,profiles:[resource],store:h.references.store)
            let value=try copy(h,profiles:mapped,references:r)
            XCTAssertEqual(value.profiles.count,h.profiles.count)
            XCTAssertEqual(value.references.profiles.count,1)
        }
    }

    func testM06InstallationOwnedKeyIsNotReattributedToTheCurrentTeam() async throws {
        try await withSelfReplacement {s in
            let h=try await pinned(s).handoff
            guard case .vault(let old,let namespace)=h.references.key.reference else{return XCTFail()}
            let key=SecretRef(id:old.id,owner:old.owner,purpose:old.purpose,
                scope:try .init(installationID:h.scope.installationID),generations:.init(),protectionClass:old.protectionClass)
            let resource=try RecoveryResource(partition:.init(family:.signingKeys,scope:key.scope,storage:.vault),
                reference:.vault(key,namespaceDigest:namespace))
            let r=SelfFlow.References(original:h.references.original,replacement:h.references.replacement,rollback:h.references.rollback,
                key:resource,profiles:h.references.profiles,store:h.references.store)
            let value=try copy(h,references:r)
            XCTAssertEqual(value.references.key,resource)
            XCTAssertNil(key.scope.accountID)
        }
    }

    func testNextLaunchRecoveryCanCommitAfterTheOriginalDispatchDeadline() async throws {
        try await withSelfReplacement {s in
            _=try await pinned(s)
            s.expireOriginal()
            try s.newLaunch()
            let outcome=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline)
            guard case .reconciled(let result,_)=outcome else{return XCTFail()}
            XCTAssertEqual(result.snapshot.state,.succeeded)
            XCTAssertEqual(s.f.events.filter{$0=="perform"}.count,1)
        }
    }

    func testSameProcessCannotUseACompletionAsNextLaunchAuthority() async throws {
        try await withSelfReplacement {s in
            _=try await pinned(s)
            guard case .awaitingNewLaunch=try await s.workflow().reconcile(s.f.material.operation,
                scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            XCTAssertFalse(s.events.contains("observe-new-launch"))
            let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
        }
    }

    func testUnchangedOldBinaryRetainsRecoveryWithoutReportingAnUpdate() async throws {
        try await withSelfReplacement(.oldBinary) {s in
            _=try await pinned(s)
            try s.newLaunch()
            guard case .previousInstallation=try await s.workflow().reconcile(s.f.material.operation,
                scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            XCTAssertFalse(s.events.contains("commit-new-launch"))
            let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
        }
    }

    func testChangedStoreOrIdentityCannotPublishAgainstTheOldHandoff() async throws {
        for mode in [SelfReplacementFixture.Mode.identityChanged,.storageChanged] {
            try await withSelfReplacement(mode) {s in
                _=try await pinned(s);try s.newLaunch()
                do {_=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()}
                catch {XCTAssertNotNil(error as? Failure)}
                XCTAssertFalse(s.events.contains("commit-new-launch"))
                let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
            }
        }
    }

    func testHandoffCASFailureNeverSuspendsOrDispatches() async throws {
        for mode in [SelfReplacementFixture.Mode.metadataSaveFailure,.metadataUnknownSave] {
            try await withSelfReplacement(mode) {s in
                guard case .pending(nil,let outcome)=try await s.workflow().execute(s.request),
                      case .recoveryRequired=outcome else{return XCTFail()}
                XCTAssertFalse(s.events.contains("suspend"))
                XCTAssertFalse(s.f.events.contains("perform"))
                let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
            }
        }
    }

    func testCancelledOrChangedIncarnationAtSuspensionKeepsHoldsAndDoesNotInstall() async throws {
        for mode in [SelfReplacementFixture.Mode.cancelAfterPin,.changedLaunchDuringSuspend] {
            try await withSelfReplacement(mode) {s in
                let task=Task {try await s.workflow().execute(s.request)}
                guard case .pending(let stored,let result)=try await task.value,
                      case .recoveryRequired(let recovery)=result else{return XCTFail()}
                XCTAssertNotNil(stored)
                XCTAssertEqual(recovery.failure.code,mode == .cancelAfterPin ? .cancelled : .staleGeneration)
                XCTAssertFalse(s.f.events.contains("perform"))
                let holds=try await s.journalHolds(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline)
                XCTAssertFalse(holds.0.isEmpty)
            }
        }
    }

    func testDifferentPreparedKeyCannotBePinnedAsTheSigningKey() async throws {
        try await withSelfReplacement(.wrongReferences) {s in
            guard case .pending(nil,let result)=try await s.workflow().execute(s.request),
                  case .recoveryRequired(let recovery)=result else{return XCTFail()}
            XCTAssertEqual(recovery.failure.code,.staleGeneration)
            XCTAssertFalse(s.events.contains("persist"))
            XCTAssertFalse(s.f.events.contains("perform"))
        }
    }

    func testMissingHandoffIsExplicitlyIncompleteAndCannotAcquireOrInstall() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow()
            guard case .incomplete(.unavailable)=try await flow.reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            XCTAssertTrue(s.f.events.isEmpty)
            XCTAssertFalse(s.events.contains("observe-new-launch"))
        }
    }

    func testPartialInventoryCannotAuthorizeReplacementOrARelease() async throws {
        try await withSelfReplacement(.incomplete) {s in
            guard case .pending(let receipt,_)=try await s.workflow().execute(s.request) else{return XCTFail()}
            XCTAssertNotNil(receipt)
            XCTAssertFalse(s.events.contains("suspend"))
            XCTAssertFalse(s.f.events.contains("perform"))
            try s.newLaunch()
            guard case .incomplete(.partial)=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
        }
    }

    func testMalformedPrivateMetadataIsTypedAndDoesNotPublishOrLoseTheOriginal() async throws {
        try await withSelfReplacement(.corruptMetadata) {s in
            guard case .pending(let receipt,_)=try await s.workflow().execute(s.request) else{return XCTFail()}
            XCTAssertNotNil(receipt)
            XCTAssertFalse(s.f.events.contains("perform"))
            try s.newLaunch()
            do {_=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()}
            catch {XCTAssertNotNil(error as? Failure);XCTAssertFalse(String(reflecting:error).contains("invalid-private-handoff"))}
            let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
        }
    }

    func testUnsupportedMetadataVersionCannotBeInterpretedAsCurrent() async throws {
        try await withSelfReplacement {s in
            let h=try await pinned(s).handoff
            XCTAssertThrowsError(try copy(h,version:2)){XCTAssertEqual(($0 as? Failure)?.code,.invalidInput)}
        }
    }

    func testARepeatedExecutionCannotReplaceTwice() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow()
            _=try await flow.execute(s.request)
            do {_=try await flow.execute(s.request);XCTFail()} catch {XCTAssertNotNil(error as? Failure)}
            XCTAssertEqual(s.f.events.filter{$0=="perform"}.count,1)
        }
    }

    func testFreshInstallUsesTheSameHandoffWithoutInventingRollbackState() async throws {
        try await withSelfReplacement(kind:.install) {s in
            let result=try await pinned(s)
            XCTAssertNil(result.handoff.prior)
            XCTAssertNil(result.handoff.references.rollback)
            try s.newLaunch()
            guard case .reconciled(let current,_)=try await s.workflow().reconcile(s.f.material.operation,
                scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            XCTAssertNotNil(current.record)
        }
    }


    func testFreshDeadlineDoesNotBypassTheRequiredM17RecoveryApproval() async throws {
        try await withSelfReplacement(.withoutRecoveryApproval) {s in
            _=try await pinned(s);s.expireOriginal();try s.newLaunch()
            do {_=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()}
            catch {XCTAssertEqual((error as? Failure)?.code,.userRejected)}
            let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
            XCTAssertEqual(s.f.events.filter{$0=="perform"}.count,1)
        }
    }

    func testRecoveredPublicationRollbackPreservesTheLastGoodSlotAndPhysicalHolds() async throws {
        try await withSelfReplacement(.commitRollback) {s in
            let bound=try await pinned(s);try s.newLaunch()
            do {_=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()}
            catch {XCTAssertNotNil(error as? Failure)}
            let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
            let holds=try await s.journalHolds(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline)
            XCTAssertTrue(holds.0.contains {if case .operationHold(let hold)=$0{return hold.resource==bound.file};return false})
        }
    }

    func testUnknownCommitIsResolvedByExactReadbackWithoutAnotherInstallOrWrite() async throws {
        try await withSelfReplacement(.commitUnknown) {s in
            _=try await pinned(s);try s.newLaunch()
            do {_=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()}
            catch {XCTAssertEqual((error as? Failure)?.code,.unknownOutcome)}
            guard case .reconciled(let first,_)=try await s.workflow().reconcile(s.f.material.operation,
                scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            let revision=try await s.f.store.recoveryStoreRevision(schema:s.f.material.schema)
            guard case .reconciled(let second,_)=try await s.workflow().reconcile(s.f.material.operation,
                scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            let after=try await s.f.store.recoveryStoreRevision(schema:s.f.material.schema)
            XCTAssertEqual(first.snapshot,second.snapshot)
            XCTAssertEqual(revision,after)
            XCTAssertEqual(s.f.events.filter{$0=="perform"}.count,1)
        }
    }

    func testDeadlineAtSuspensionRetainsDurableHandoffAndPreventsDispatch() async throws {
        try await withSelfReplacement(.deadlineAfterPin) {s in
            guard case .pending(let receipt,let result)=try await s.workflow().execute(s.request),
                  case .recoveryRequired(let recovery)=result else{return XCTFail()}
            XCTAssertNotNil(receipt);XCTAssertEqual(recovery.failure.code,.deadlineExceeded)
            XCTAssertFalse(s.f.events.contains("perform"))
        }
    }

    func testCancellationAfterTheInitialOwnerReadStopsBeforeAcquisition() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow(current:{withUnsafeCurrentTask{$0?.cancel()};return s.launch})
            let task=Task {try await flow.execute(s.request)}
            do {_=try await task.value;XCTFail()} catch {XCTAssertEqual((error as? Failure)?.code,.cancelled)}
            XCTAssertTrue(s.f.events.isEmpty)
        }
    }

    func testCancellationAfterRestartReadCannotDeliverARecoveryProjection() async throws {
        try await withSelfReplacement {s in
            _=try await pinned(s);try s.newLaunch()
            let flow=s.workflow(reader:{op,scope,deadline in
                let value=try await s.read(op,scope,deadline);withUnsafeCurrentTask{$0?.cancel()};return value
            })
            let task=Task {try await flow.reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline)}
            do {_=try await task.value;XCTFail()} catch {XCTAssertEqual((error as? Failure)?.code,.cancelled)}
            XCTAssertFalse(s.events.contains("observe-new-launch"))
        }
    }

    func testAChangedLaunchAfterObservationCannotCommitThePreviousObservation() async throws {
        try await withSelfReplacement {s in
            _=try await pinned(s);try s.newLaunch()
            let flow=s.workflow(observer:{stored,launch,deadline in
                let value=try await s.observe(stored,launch,deadline);try s.newLaunch();return value
            })
            do {_=try await flow.reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()}
            catch {XCTAssertEqual((error as? Failure)?.code,.integrityFailure)}
            XCTAssertFalse(s.events.contains("commit-new-launch"))
        }
    }

    func testForeignOperationAndScopeCannotReadTheCapturedHandoff() async throws {
        try await withSelfReplacement {s in
            _=try await pinned(s)
            let foreign=s.f.material.base.newOperation()
            guard case .incomplete(.unavailable)=try await s.workflow().reconcile(foreign,scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            let other=try Scope(installationID:InstallationID(UUID()),accountID:s.f.selection.scope.accountID,
                teamID:s.f.selection.scope.teamID,deviceID:s.f.selection.scope.deviceID,appID:s.f.selection.scope.appID)
            do {_=try await s.workflow().reconcile(s.f.material.operation,scope:other,deadline:s.freshDeadline);XCTFail()}
            catch {XCTAssertNotNil(error as? Failure)}
            XCTAssertFalse(s.events.contains("observe-new-launch"))
        }
    }

    func testAcknowledgementAndTerminalOutcomeDoNotReleaseExactHandoffOrOriginalHolds() async throws {
        try await withSelfReplacement {s in
            let bound=try await pinned(s);try s.newLaunch()
            guard case .reconciled=try await s.workflow().reconcile(s.f.material.operation,
                scope:s.f.selection.scope,deadline:s.freshDeadline) else{return XCTFail()}
            let m=s.f.material
            let journal=OperationJournalStore(store:s.f.store,schema:m.schema)
            let outbox=CommittedEventOutbox(journal:journal)
            var cursor=EventSequence(rawValue:0)
            while true {
                let request=CommittedEventReplayRequest(operationID:m.operation.operationID,owner:.appManagement,
                    scope:m.scope.scope,generations:m.scope.generations,after:cursor)
                guard case .events(let page)=try await outbox.replay(request) else{return XCTFail()}
                for event in page.events {
                    let ackRequest=CommittedEventReplayRequest(operationID:m.operation.operationID,owner:.appManagement,
                        scope:m.scope.scope,generations:m.scope.generations,after:cursor)
                    guard case .acknowledged(let next)=try await journal.acknowledgeConsumerEvent(event,request:ackRequest,
                        consumer:.diagnostics) else{return XCTFail()}
                    cursor=next
                }
                if !page.hasMore{break}
            }
            for resource in bound.resources {
                guard case .file(let file)=resource.reference else{continue}
                let rows=try await s.journalHolds(m.operation,scope:resource.key.partition.scope,deadline:s.freshDeadline,
                    family:resource.key.partition.family,root:file.rootID)
                guard case .complete=rows.1 else{return XCTFail()}
                XCTAssertTrue(rows.0.contains {if case .operationHold(let h)=$0{return h.resource==resource};return false})
            }
            let recovery=try ResourceRecoveryStore(store:s.f.store,schema:m.schema,clock:m.clock)
            let revision=try await s.f.store.recoveryStoreRevision(schema:m.schema)
            let request=try RecoveryHoldResolutionRequest(owner:.appManagement,resource:bound.file,
                subject:.operation(m.operation),expectedStoreRevision:revision,resolutionAttemptID:UUID())
            do {_=try await recovery.resolveHold(.init(request:request,approvingOwner:.appManagement));XCTFail()}
            catch {XCTAssertEqual((error as? Failure)?.code,.unavailable)}
            let after=try await s.f.store.recoveryStoreRevision(schema:m.schema)
            XCTAssertEqual(after,revision)
        }
    }

    func testPrivateValuesRemainAbsentFromSupportedDiagnostics() async throws {
        try await withSelfReplacement {s in
            let bound=try await pinned(s)
            let text=[String(describing:bound),String(reflecting:bound),String(describing:bound.handoff),
                String(reflecting:bound.handoff),String(reflecting:s.request),String(reflecting:s.launch),
                String(reflecting:bound.handoff.references),String(describing:bound.handoff.profiles[0]),
                String(reflecting:bound.handoff.profiles[0])].joined()
            let privateValues=[s.f.selection.scope.installationID.rawValue.uuidString,
                s.f.material.installed.deviceID.rawValue.uuidString,
                s.f.material.installed.effectiveBundleID.rawValue,s.f.material.manifest.originalMainBundleID.rawValue,
                bound.handoff.original.storageReferenceID.uuidString,bound.handoff.profiles[0].uuid.uuidString,"private-running-bundle-location"]
            for value in privateValues{XCTAssertFalse(text.localizedCaseInsensitiveContains(value))}
        }
    }


    func testRevisionBoundJournalInventoryEnumeratesEveryExactOwnerFamilyAndTerminalCoverage() async throws {
        try await withSelfReplacement {s in
            let bound=try await pinned(s),m=s.f.material
            let recovery=try ResourceRecoveryStore(store:s.f.store,schema:m.schema,clock:m.clock)
            let view=try await recovery.beginRecovery(.init(installationID:m.base.installation,deadline:s.freshDeadline))
            var pages=0
            for partition in Set(bound.resources.map{$0.key.partition}) {
                let query=try RecoveryInventoryQuery(view:view,target:.journal(partition))
                var request=try RecoveryInventoryRequest(query:query)
                var found=Set<RecoveryResource>()
                while true {
                    let page=try await recovery.journalInventory(request);pages += 1
                    for entry in page.entries {
                        if case .operationHold(let hold)=entry,
                           hold.operation.operationID==m.operation.operationID,
                           hold.operation.attemptID==m.operation.attemptID {
                            XCTAssertEqual(hold.scope,m.scope.scope)
                            XCTAssertEqual(hold.generations,m.scope.generations)
                            found.insert(hold.resource)
                        }
                    }
                    switch page.end {
                    case .next(let cursor):
                        let repeated=try await recovery.journalInventory(request)
                        XCTAssertEqual(page,repeated)
                        request=try .init(query:query,after:cursor)
                    case .complete(let attestation):
                        XCTAssertEqual(attestation.query,query)
                        XCTAssertEqual(found,Set(bound.resources.filter{$0.key.partition==partition}))
                    case .incomplete: XCTFail()
                    }
                    if case .next=page.end {continue};break
                }
            }
            await recovery.endRecovery(view)
            XCTAssertEqual(pages,Set(bound.resources.map{$0.key.partition}).count)
        }
    }

    func testEndedRecoveryViewAndForgedCursorCannotEstablishCompleteCoverage() async throws {
        try await withSelfReplacement {s in
            let bound=try await pinned(s),m=s.f.material
            let recovery=try ResourceRecoveryStore(store:s.f.store,schema:m.schema,clock:m.clock,discoveryRowsPerPage:1)
            let view=try await recovery.beginRecovery(.init(installationID:m.base.installation,deadline:s.freshDeadline))
            let query=try RecoveryInventoryQuery(view:view,target:.journal(bound.file.key.partition))
            let forged=try RecoveryInventoryCursor(id:UUID(),query:query,scannedCount:1,inventoryRevision:view.revision.value)
            do {_=try await recovery.journalInventory(.init(query:query,after:forged));XCTFail()}
            catch {XCTAssertNotNil(error as? Failure)}
            await recovery.endRecovery(view)
            do {_=try await recovery.journalInventory(.init(query:query));XCTFail()}
            catch {XCTAssertNotNil(error as? Failure)}
        }
    }

    func testWrongIdentityAndRevisionCannotConstructASelfUpdateRequest() async throws {
        try await withSelfReplacement {s in
            let launch=s.launch
            let foreign=InstalledApplicationKey(deviceID:launch.application.deviceID,effectiveBundleID:try .init("private.foreign.self"))
            let wrong=SelfFlow.Launch(incarnation:launch.incarnation,application:foreign,
                bundleLocation:launch.bundleLocation,storageBinding:launch.storageBinding)
            XCTAssertThrowsError(try SelfFlow.Request(installation:s.request.installation,prior:s.f.before,launch:wrong)) {
                XCTAssertEqual(($0 as? Failure)?.code,.staleGeneration)
            }
            XCTAssertThrowsError(try SelfFlow.Request(installation:s.request.installation,prior:nil,launch:launch))
            XCTAssertTrue(s.f.events.isEmpty)
        }
    }


    func testPhysicalProfileListMustCoverEveryDistinctPreparedProfileExactly() async throws {
        try await withSelfReplacement {s in
            let h=try await pinned(s).handoff
            let first=try XCTUnwrap(h.references.profiles.first)
            XCTAssertGreaterThan(h.references.profiles.count,1)
            guard case .file(let file)=first.reference else{return XCTFail()}
            let duplicates=try h.references.profiles.dropFirst().map {_ in
                let duplicate=try ProtectedFileReference(id:UUID(),rootID:file.rootID,owner:file.owner,operation:file.operation,
                    scope:file.scope,generations:file.generations,digest:file.digest,byteCount:file.byteCount,revision:file.revision)
                return try RecoveryResource(partition:first.key.partition,reference:.file(duplicate))
            }
            let r=SelfFlow.References(original:h.references.original,replacement:h.references.replacement,rollback:h.references.rollback,
                key:h.references.key,profiles:[first]+duplicates,store:h.references.store)
            XCTAssertThrowsError(try copy(h,references:r)){XCTAssertEqual(($0 as? Failure)?.code,.integrityFailure)}
        }
    }

    func testPrecancelledRecoveryDoesNotReadThePrivateFile() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow()
            let task=Task {withUnsafeCurrentTask{$0?.cancel()};return try await flow.reconcile(
                s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline)}
            do {_=try await task.value;XCTFail()} catch {XCTAssertEqual((error as? Failure)?.code,.cancelled)}
            XCTAssertTrue(s.events.isEmpty)
        }
    }

    func testCleanupFailureCannotReplaceTheUncertainInstallOrReleaseItsDurableHolds() async throws {
        try await withSourcePipeline(.cleanup,kind:.selfUpdate,useCatalogRelease:true) {f in
            let s=try SelfReplacementFixture(f,mode:.success)
            guard case .pending(let receipt,let result)=try await s.workflow().execute(s.request),
                  case .recoveryRequired(let recovery)=result else{return XCTFail()}
            XCTAssertNotNil(receipt);XCTAssertEqual(recovery.failure.code,.unavailable)
            XCTAssertFalse(recovery.cleanupFailures.isEmpty)
            let rows=try await s.journalHolds(f.material.operation,scope:f.selection.scope,deadline:s.freshDeadline)
            XCTAssertFalse(rows.0.isEmpty)
            let record=try await f.record();XCTAssertEqual(record,f.before)
        }
    }


    func testGenerationChangeAtRecoveryPublicationCannotChangeTheInstalledSlot() async throws {
        try await withSelfReplacement(.staleAtCommit) {s in
            _=try await pinned(s);try s.newLaunch()
            do {_=try await s.workflow().reconcile(s.f.material.operation,scope:s.f.selection.scope,deadline:s.freshDeadline);XCTFail()}
            catch {XCTAssertEqual((error as? Failure)?.code,.staleGeneration)}
            let record=try await s.f.record();XCTAssertEqual(record,s.f.before)
        }
    }

    func testConcurrentExecutionClaimsOnlyOneNativeReplacement() async throws {
        try await withSelfReplacement {s in
            let flow=s.workflow()
            let success=await withTaskGroup(of:Bool.self,returning:Int.self) {group in
                for _ in 0..<2 {group.addTask {do {_=try await flow.execute(s.request);return true}catch{return false}}}
                var count=0;for await result in group {if result {count += 1}};return count
            }
            XCTAssertEqual(success,1)
            XCTAssertEqual(s.f.events.filter{$0=="perform"}.count,1)
        }
    }


    func testRowBudgetExhaustionIsExplicitlyPartialAndNeverEmptyContinuation() async throws {
        try await withSelfReplacement {s in
            _=try await pinned(s);let m=s.f.material
            let recovery=try ResourceRecoveryStore(store:s.f.store,schema:m.schema,clock:m.clock,discoveryRowsPerPage:1)
            let view=try await recovery.beginRecovery(.init(installationID:m.base.installation,deadline:s.freshDeadline))
            let partition=try RecoveryPartition(family:.selfUpdateHandoff,scope:m.scope.scope,storage:.files(rootID:UUID()))
            let query=try RecoveryInventoryQuery(view:view,target:.journal(partition))
            let page=try await recovery.journalInventory(.init(query:query))
            XCTAssertTrue(page.entries.isEmpty)
            guard case .incomplete(.partial)=page.end else{return XCTFail()}
            await recovery.endRecovery(view)
        }
    }

    private func pinned(_ s:SelfReplacementFixture) async throws -> SelfFlow.Stored {
        guard case .pending(let stored,let result)=try await s.workflow().execute(s.request) else {throw CocoaError(.fileReadUnknown)}
        if case .recoveryRequired(let recovery)=result {XCTAssertEqual(recovery.failure.code,.unavailable)}
        return try XCTUnwrap(stored)
    }

    private func copy(_ h:SelfFlow.Handoff,version:UInt8?=nil,profiles:[SelfFlow.Profile]?=nil,
                      references:SelfFlow.References?=nil) throws -> SelfFlow.Handoff {
        try .init(version:version ?? h.version,operation:h.operation,scope:h.scope,generations:h.generations,
            planVersion:h.planVersion,basedOnJournalRevision:h.basedOnJournalRevision,prior:h.prior,original:h.original,
            manifest:h.manifest,replacement:h.replacement,signer:h.signer,profiles:profiles ?? h.profiles,
            targetVersion:h.targetVersion,launch:h.launch,references:references ?? h.references)
    }

}
