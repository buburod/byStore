@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0015Tests: XCTestCase {
    func testConfirmedInstallOpensOnlyItsExactCurrentSlotWithoutChangingTheCommit() async throws {
        try await withAutomaticOpen { f, input in
            let counts=OpenCounts()
            let flow=opener(f,input:input,current:{ q in
                await counts.read();return try await currentInstalled(q,f)
            },open:{ q in
                await counts.open();XCTAssertEqual(q.record,input.record);return true
            })
            guard case .opened=await flow.execute(input) else{return XCTFail()}
            let calls=await counts.values;XCTAssertEqual(calls.read,2);XCTAssertEqual(calls.open,1)
            let saved=try await f.record();XCTAssertEqual(saved,input.record)
            XCTAssertTrue(input.configuration.isAutoLaunchAppAfterInstallEnabled)
            XCTAssertEqual(input.configuration.revision,input.installation.selection.configurationRevision)
        }
    }

    func testDefaultDisabledDoesNotConsultLaunchFacilities() async throws {
        try await withAutomaticOpen(enabled:false) { f,input in
            let flow=opener(f,input:input,current:{ _ in XCTFail();return nil },open:{_ in XCTFail();return true})
            guard case .skipped(.disabled)=await flow.execute(input) else{return XCTFail()}
            let saved=try await f.record();XCTAssertEqual(saved,input.record)
        }
    }

    func testByStoreIsExcludedEvenWhenThePreferenceIsEnabled() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,selfSlot:input.record.key,
                current:{_ in XCTFail();return nil},open:{_ in XCTFail();return true})
            guard case .skipped(.byStore)=await flow.execute(input) else{return XCTFail()}
        }
    }

    func testDifferentDeviceCannotSupplyTheByStoreExclusionContext() async throws {
        try await withAutomaticOpen { f,input in
            let foreign=InstalledApplicationKey(deviceID:.init(UUID()),effectiveBundleID:input.record.key.effectiveBundleID)
            let flow=opener(f,input:input,selfSlot:foreign,current:{_ in XCTFail();return nil},open:{_ in XCTFail();return true})
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.staleGeneration)
        }
    }

    func testUnknownInstallationCannotBeConstructedAsAnOpenRequest() async throws {
        try await withSourcePipeline(.lost,autoLaunch:true) { f in
            let result=try await f.source().execute(f.sourceRequest)
            XCTAssertThrowsError(try AutomaticOpenAfterInstall.Request(installation:f.installation(),outcome:result)) {
                XCTAssertEqual(($0 as? Failure)?.code,.unavailable)
            }
        }
    }

    func testACommittedResultCannotAuthorizeAnotherOperationOrScope() async throws {
        try await withSourcePipeline(autoLaunch:true) { f in
            let outcome=try await f.source().execute(f.sourceRequest)
            try await withSourcePipeline(autoLaunch:true) { other in
                XCTAssertThrowsError(try AutomaticOpenAfterInstall.Request(installation:other.installation(),outcome:outcome))
            }
        }
    }

    func testRemovedOrStaleRecordStopsBeforeOpen() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,current:{_ in nil},open:{_ in XCTFail();return true})
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.staleGeneration)
            XCTAssertEqual(failure.effectCertainty,.unavailable)
            let saved=try await f.record();XCTAssertEqual(saved,input.record)
        }
    }

    func testUncommittedSuccessEnvelopeCannotReplaceTheM17Receipt() async throws {
        try await withSourcePipeline(.rollback,autoLaunch:true) {f in
            let result=try await f.source().execute(f.sourceRequest)
            guard case .recoveryRequired(let recovery)=result,
                  let event=recovery.installation?.publication,
                  let readback=recovery.installation?.readback else{return XCTFail()}
            let uncommitted=FullInstallation.Result.installed(event,readback.installed,recovery.resources,cleanup:nil)
            let input=try AutomaticOpenAfterInstall.Request(installation:f.installation(),outcome:uncommitted)
            let flow=opener(f,input:input,open:{_ in XCTFail();return true})
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.staleGeneration)
            let saved=try await f.record();XCTAssertNil(saved)
        }
    }

    func testProtectedStoreReadFailureDoesNotChangeInstallationSuccess() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,current:{_ in throw CocoaError(.fileReadNoPermission)},open:{_ in XCTFail();return true})
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.backendFailure)
            let saved=try await f.record();XCTAssertEqual(saved,input.record)
            let receipt=try await f.repository.reconcileOutcome(input.event,installedState:input.installed,deadline:f.material.deadline)
            XCTAssertNotNil(receipt)
        }
    }

    func testCancellationBeforeReadDoesNotLaunch() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,current:{_ in XCTFail();return nil},open:{_ in XCTFail();return true})
            let task=Task {withUnsafeCurrentTask{$0?.cancel()};return await flow.execute(input)}
            guard case .failed(let failure)=await task.value else{return XCTFail()}
            XCTAssertEqual(failure.code,.cancelled)
            XCTAssertEqual(failure.effectCertainty,.cancelled)
        }
    }

    func testCancellationDuringReadDoesNotLaunch() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,current:{q in
                let current=try await currentInstalled(q,f);withUnsafeCurrentTask{$0?.cancel()};return current
            },open:{_ in XCTFail();return true})
            let task=Task {await flow.execute(input)}
            guard case .failed(let failure)=await task.value else{return XCTFail()}
            XCTAssertEqual(failure.code,.cancelled)
        }
    }

    func testDeadlineDuringReadDoesNotLaunch() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,current:{q in
                let current=try await currentInstalled(q,f)
                f.move(f.material.deadline.instant.uptimeNanoseconds);return current
            },open:{_ in XCTFail();return true})
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.deadlineExceeded)
        }
    }

    func testURLCannotOpenIsSeparateFromTheConfirmedInstallation() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,open:{_ in false})
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.unavailable)
            XCTAssertEqual(failure.effectCertainty,.unavailable)
            let saved=try await f.record();XCTAssertEqual(saved,input.record)
            XCTAssertEqual(f.events.filter{$0=="perform"}.count,1)
        }
    }

    func testOwnerErrorIsRedactedAndDoesNotTriggerInstallationOrOpenAgain() async throws {
        try await withAutomaticOpen { f,input in
            let counts=OpenCounts()
            let flow=opener(f,input:input,open:{_ in
                await counts.open();throw NSError(domain:"private-open-endpoint-sentinel",code:72)
            })
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.backendFailure)
            XCTAssertEqual(failure.effectCertainty,.unknown)
            XCTAssertFalse("\(failure) \(String(reflecting:failure))".contains("private-open-endpoint-sentinel"))
            _=await flow.execute(input)
            let calls=await counts.values;XCTAssertEqual(calls.open,1)
            let saved=try await f.record();XCTAssertEqual(saved,input.record)
        }
    }

    func testStaleGenerationAfterHandoffCannotReportAnAuthoritativeOpen() async throws {
        try await withAutomaticOpen { f,input in
            let counts=OpenCounts()
            let flow=opener(f,input:input,current:{q in
                await counts.read()
                if await counts.values.read > 1 {return nil}
                return try await currentInstalled(q,f)
            })
            guard case .failed(let failure)=await flow.execute(input) else{return XCTFail()}
            XCTAssertEqual(failure.code,.staleGeneration)
            XCTAssertEqual(failure.effectCertainty,.unknown)
        }
    }

    func testCancellationAndExpiryAfterHandoffRemainUnknownWithoutReplay() async throws {
        for cancel in [true,false] {
            try await withAutomaticOpen { f,input in
                let flow=opener(f,input:input,open:{_ in
                    if cancel {withUnsafeCurrentTask{$0?.cancel()}}
                    else {f.move(f.material.deadline.instant.uptimeNanoseconds)}
                    return true
                })
                let task=Task {await flow.execute(input)}
                guard case .failed(let failure)=await task.value else{return XCTFail()}
                XCTAssertEqual(failure.code,cancel ? .cancelled : .deadlineExceeded)
                XCTAssertEqual(failure.effectCertainty,.unknown)
                let saved=try await f.record();XCTAssertEqual(saved,input.record)
            }
        }
    }

    func testConcurrentAndRepeatedFollowupsInvokeTheLaunchFacilityOnce() async throws {
        try await withAutomaticOpen { f,input in
            let counts=OpenCounts()
            let flow=opener(f,input:input,open:{_ in await counts.open();await Task.yield();return true})
            async let first=flow.execute(input)
            async let second=flow.execute(input)
            let outcomes=await [first,second]
            XCTAssertEqual(outcomes.filter{if case .opened=$0{return true};return false}.count,1)
            let calls=await counts.values;XCTAssertEqual(calls.open,1)
            XCTAssertEqual(f.events.filter{$0=="perform"}.count,1)
        }
    }

    func testBorrowCleanupFailureDoesNotEraseConfirmedInstallationOrInventALaunchFailure() async throws {
        try await withSourcePipeline(.cleanup,autoLaunch:true) {f in
            let result=try await f.source().execute(f.sourceRequest)
            guard case .installed(_,_,_,let cleanup)=result else{return XCTFail()}
            XCTAssertNotNil(cleanup)
            let input=try AutomaticOpenAfterInstall.Request(installation:f.installation(),outcome:result)
            guard case .opened=await opener(f,input:input).execute(input) else{return XCTFail()}
            let saved=try await f.record();XCTAssertEqual(saved,input.record)
        }
    }

    func testSuccessfulAndFailedDiagnosticValuesHidePrivateIdentities() async throws {
        try await withAutomaticOpen { f,input in
            let flow=opener(f,input:input,open:{_ in false})
            let result=await flow.execute(input)
            let text="\(input) \(String(reflecting:input)) \(result) \(String(reflecting:result))"
            for value in [input.record.key.effectiveBundleID.rawValue,input.record.installedApplicationID.rawValue.uuidString,
                          input.record.scope.accountID!.rawValue.uuidString,input.record.scope.teamID!.rawValue] {
                XCTAssertFalse(text.contains(value))
            }
        }
    }

    private func opener(_ f:SourcePipelineFixture,input:AutomaticOpenAfterInstall.Request,
                        selfSlot:InstalledApplicationKey?=nil,current:AutomaticOpenAfterInstall.Current?=nil,
                        open: @escaping AutomaticOpenAfterInstall.Open={_ in true}) -> AutomaticOpenAfterInstall {
        let own=selfSlot ?? InstalledApplicationKey(deviceID:f.material.installed.deviceID,
            effectiveBundleID:try! EffectiveBundleID("example.byStore"))
        return .init(byStoreSlot:own,current:current ?? {q in try await currentInstalled(q,f)},open:open,clock:f)
    }
}

private func withAutomaticOpen(enabled:Bool=true,
    _ body:(SourcePipelineFixture,AutomaticOpenAfterInstall.Request) async throws -> Void) async throws {
    try await withSourcePipeline(autoLaunch:enabled) {f in
        let request=try f.installation()
        let outcome=try await f.source().execute(f.sourceRequest)
        let input=try AutomaticOpenAfterInstall.Request(installation:request,outcome:outcome)
        try await body(f,input)
    }
}

private func currentInstalled(_ q:AutomaticOpenAfterInstall.Request,_ f:SourcePipelineFixture) async throws -> InstalledApplicationRecord? {
    guard try await f.repository.reconcileOutcome(q.event,installedState:q.installed,deadline:f.material.deadline) != nil,
          try await f.repository.recoverySnapshot(q.event.operationID,scope:q.installed.scope,
            generations:q.installed.generations,deadline:f.material.deadline) == q.event.terminalSnapshot else {
        throw f.fixtureFailure(.staleGeneration)
    }
    return try await f.record()
}

private actor OpenCounts {
    private var reads=0,opens=0
    var values:(read:Int,open:Int){(reads,opens)}
    func read(){reads+=1}
    func open(){opens+=1}
}
