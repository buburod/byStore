import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreWorkflows

final class BSTCFG0026Tests: XCTestCase {
    func testAnisetteInteractiveBatchRejectsWholeCandidateWithoutPartialAcceptance() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, _, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        let before = await session.state()

        do {
            _ = try await session.updateInteractive([
                ConfigurationEditorFieldChange(field: .anisetteClientInfo, value: "candidate-canary"),
                ConfigurationEditorFieldChange(
                    field: .anisetteUserAgent,
                    value: String(repeating: "x", count: 4_097)
                )
            ])
            XCTFail("An invalid field must reject the complete interactive batch.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        let after = await session.state()
        XCTAssertEqual(after.candidate, before.candidate)
        XCTAssertEqual(after.changePlan, before.changePlan)
        XCTAssertEqual(after.baseSnapshotID, before.baseSnapshotID)
    }

    func testViewModeSwitchIsSessionOnlyAndKeepsOneRevisionBoundCandidate() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        let before = await session.state()
        let raw = try await session.selectViewMode(rawValue: 1)

        XCTAssertEqual(raw.viewMode, .rawJSON)
        XCTAssertEqual(raw.candidate, before.candidate)
        XCTAssertEqual(raw.baseSnapshotID, before.baseSnapshotID)
        XCTAssertEqual(raw.changePlan.baseSnapshotID, before.changePlan.baseSnapshotID)
        let presentationJSON = try await session.rawJSONForPresentation()
        let presentationObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(presentationJSON.utf8)) as? [String: String]
        )
        XCTAssertEqual(presentationObject, ["clientInfo": "existing-client"])
        XCTAssertEqual(try ConfigurationEditorViewMode(validatingRawValue: 0), .interactive)
        XCTAssertEqual(try ConfigurationEditorViewMode(validatingRawValue: 1), .rawJSON)
        XCTAssertThrowsError(try ConfigurationEditorViewMode(validatingRawValue: 2))

        let persisted = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(persisted, fixture.initialSnapshot)
        XCTAssertNil(fixture.schema.registry.resolve("SET-186"))
        XCTAssertNil(fixture.schema.registry.resolve("SET-187"))
        XCTAssertTrue(String(describing: raw).contains("<redacted>"))
        XCTAssertFalse(String(describing: raw).contains("existing-client"))
        XCTAssertFalse(String(reflecting: raw).contains("existing-client"))
    }

    func testAnisetteRawDecodeIsTypedAndInvalidInputPreservesCandidateAndLastGoodSnapshot() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: 1)
        let initialCandidate = await session.state().candidate
        let validJSON = #"{"clientInfo":"new-private-client","userAgent":"private-agent"}"#
        _ = try await session.editRawJSON(validJSON)
        let decoded = try await session.decodeRawJSON()

        XCTAssertEqual(decoded.candidate.baseSnapshotID, fixture.initialSnapshot.id)
        XCTAssertEqual(decoded.candidate.entries.count, 9)
        XCTAssertEqual(decoded.candidate.entries.first(where: { $0.identifier == "SET-012" })?.action,
                       .set(.string("new-private-client")))
        XCTAssertNotEqual(decoded.candidate, initialCandidate)
        XCTAssertEqual(decoded.changePlan.baseSnapshotID, fixture.initialSnapshot.id)
        XCTAssertEqual(decoded.changePlan.proposedSnapshotID.revision.rawValue, fixture.initialSnapshot.revision.rawValue + 1)
        let renderedJSON = try await session.rawJSONForPresentation()
        let renderedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(renderedJSON.utf8)) as? [String: String]
        )
        XCTAssertEqual(renderedObject, [
            "clientInfo": "new-private-client",
            "userAgent": "private-agent"
        ])

        let rejectedInputs = [
            #"{"clientInfo":"first","clientInfo":"second"}"#,
            #"{"clientInfo":"first","CLIENTINFO":"second"}"#,
            #"{"unrecognizedPrivateKey":"private-value"}"#,
            #"{"clientInfo":42}"#,
            #"{"clientInfo":null}"#,
            #"{"clientInfo":["not","a","string"]}"#
        ]
        for input in rejectedInputs {
            _ = try await session.editRawJSON(input)
            do {
                _ = try await session.decodeRawJSON()
                XCTFail("Expected invalid raw configuration to be rejected.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .invalidInput)
            }
            let unchanged = await session.state()
            XCTAssertEqual(unchanged.candidate, decoded.candidate)
        }

        do {
            _ = try await session.save()
            XCTFail("Malformed raw text must not commit the last typed candidate implicitly.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let stored = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(stored, fixture.initialSnapshot)
        let commitAttempts = await repository.commitAttempts()
        XCTAssertEqual(commitAttempts, 0)
    }

    func testSideSignRawRoundTripRejectsMissingOrUnexpectedFieldsAndKeepsModeSeparate() async throws {
        let fixture = try EditorFixture(editor: .sideSign)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .sideSign,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        let interactive = await session.state()
        let raw = try await session.selectViewMode(rawValue: 1)
        XCTAssertEqual(raw.candidate, interactive.candidate)
        XCTAssertEqual(raw.candidate.entries.count, 10)

        let json = try EditorFixture.sideSignJSON(service: "iCloud-test")
        let imported = try await session.importRawJSON(json)
        XCTAssertEqual(imported.candidate.entries.count, 10)
        XCTAssertEqual(imported.candidate.entries.first(where: { $0.identifier == "SET-115" })?.action,
                       .set(.string("iCloud-test")))
        let renderedJSON = try await session.rawJSONForPresentation()
        let renderedObject = try JSONSerialization.jsonObject(with: Data(renderedJSON.utf8))
        XCTAssertNotNil(renderedObject as? [String: Any])

        let candidateBeforeReject = imported.candidate
        for invalid in [#"{"grandSlam":{},"appleAuth":{},"developerServices":{}}"#,
                        #"{"grandSlam":{"service":"x","service":"y"},"appleAuth":{},"developerServices":{}}"#,
                        #"{"grandSlam":{},"appleAuth":{},"developerServices":{},"private":"value"}"#] {
            do {
                _ = try await session.importRawJSON(Data(invalid.utf8))
                XCTFail("Expected invalid SideSign JSON to be rejected.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .invalidInput)
            }
            let unchanged = await session.state()
            XCTAssertEqual(unchanged.candidate, candidateBeforeReject)
        }

        _ = try await session.selectViewMode(rawValue: 0)
        do {
            _ = try await session.updateInteractive(field: .sideSignGrandSlamService, value: "updated")
            let updated = await session.state()
            XCTAssertEqual(updated.candidate.entries.first(where: { $0.identifier == "SET-115" })?.action,
                           .set(.string("updated")))
            XCTAssertEqual(updated.baseSnapshotID, fixture.initialSnapshot.id)
        } catch {
            XCTFail("A valid interactive update should produce a typed candidate: \(error)")
        }
        let finalSnapshot = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(finalSnapshot, fixture.initialSnapshot)
    }

    func testRawInputIsByteBoundedAndRejectsExcessiveNestingBeforeMaterialization() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, _, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: 1)
        let before = await session.state().candidate

        do {
            _ = try await session.editRawJSON(String(repeating: "x", count: ConfigurationEditorSession.maximumRawJSONBytes + 1))
            XCTFail("Oversized editor text must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let deeplyNested = "{" + String(repeating: "\"a\":[", count: 10) + "0" + String(repeating: "]", count: 10) + String(repeating: "}", count: 10)
        do {
            _ = try await session.importRawJSON(Data(deeplyNested.utf8))
            XCTFail("Excessive JSON nesting must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let after = await session.state()
        XCTAssertEqual(after.candidate, before)
    }

    func testScopeRevisionAndCompleteSnapshotValidationStayAtM02Boundary() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, _) = try fixture.makeService()
        let wrongScope = try SettingScope(
            installationID: fixture.scope.identity.installationID,
            accountID: fixture.scope.identity.accountID
        )
        let wrongScopeContext = try fixture.context(for: wrongScope, revision: fixture.initialSnapshot.revision)
        do {
            _ = try await ConfigurationEditorSession.open(
                editor: .anisette,
                configuration: service,
                scope: wrongScope,
                context: wrongScopeContext
            )
            XCTFail("Anisette editor requires the account-provider scope.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let readsAfterWrongScope = await repository.snapshotReads()
        XCTAssertEqual(readsAfterWrongScope, 0)

        let staleContext = try fixture.context(
            for: fixture.scope,
            revision: ConfigurationRevision(rawValue: fixture.initialSnapshot.revision.rawValue - 1)
        )
        do {
            _ = try await ConfigurationEditorSession.open(
                editor: .anisette,
                configuration: service,
                scope: fixture.scope,
                context: staleContext
            )
            XCTFail("A context bound to an older revision must fail closed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let unknownSetting = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-999"), scope: fixture.scope),
            value: try SettingValue(string: "unrelated-invalid-value"),
            businessOwner: .configuration
        )
        let malformed = try ConfigSnapshot(
            id: fixture.initialSnapshot.id,
            scope: fixture.scope,
            settings: fixture.initialSnapshot.settings + [unknownSetting],
            compatibilityEntries: fixture.initialSnapshot.compatibilityEntries
        )
        let malformedRepository = EditorConfigurationRepository(
            initial: malformed,
            schema: fixture.schema,
            generations: fixture.generations,
            now: fixture.now
        )
        let malformedService = try fixture.makeService(repository: malformedRepository).0
        do {
            _ = try await ConfigurationEditorSession.open(
                editor: .anisette,
                configuration: malformedService,
                scope: fixture.scope,
                context: fixture.context
            )
            XCTFail("The M02 repository read must reject an unrelated unknown typed row before editor delivery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
    }

    func testStaleGenerationAndExpiredDeadlineRejectPreviewWithoutMutation() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        await repository.replaceGenerations(ContextGenerations(account: AccountGeneration(rawValue: 9)))
        do {
            _ = try await session.updateInteractive(field: .anisetteClientInfo, value: "new")
            XCTFail("A changed account generation must invalidate the frozen editor candidate.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let afterGenerationFailure = try await repository.snapshot(fixture.scope)
        let generationFailureCommits = await repository.commitAttempts()
        XCTAssertEqual(afterGenerationFailure, fixture.initialSnapshot)
        XCTAssertEqual(generationFailureCommits, 0)

        let expiredFixture = try EditorFixture(editor: .anisette)
        let expiredContext = try expiredFixture.context(
            for: expiredFixture.scope,
            revision: expiredFixture.initialSnapshot.revision,
            deadline: expiredFixture.now.addingTimeInterval(-1)
        )
        let (expiredService, expiredRepository, _) = try expiredFixture.makeService(
            clockDate: expiredFixture.now
        )
        do {
            _ = try await ConfigurationEditorSession.open(
                editor: .anisette,
                configuration: expiredService,
                scope: expiredFixture.scope,
                context: expiredContext
            )
            XCTFail("An expired frozen context must not create an editor session.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let afterExpiredOpen = try await expiredRepository.snapshot(expiredFixture.scope)
        let expiredCommitAttempts = await expiredRepository.commitAttempts()
        XCTAssertEqual(afterExpiredOpen, expiredFixture.initialSnapshot)
        XCTAssertEqual(expiredCommitAttempts, 0)
    }

    func testCancellationBeforeAndAfterSnapshotReadDoesNotDeliverSession() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, _) = try fixture.makeService()
        let beforeReadGate = EditorTestBarrier()
        let beforeReadTask = Task {
            await beforeReadGate.pause()
            return try await ConfigurationEditorSession.open(
                editor: .anisette,
                configuration: service,
                scope: fixture.scope,
                context: fixture.context
            )
        }
        await beforeReadGate.waitUntilPaused()
        beforeReadTask.cancel()
        await beforeReadGate.release()
        do {
            _ = try await beforeReadTask.value
            XCTFail("A cancelled open request must not deliver a session.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let readsBeforeSnapshot = await repository.snapshotReads()
        XCTAssertEqual(readsBeforeSnapshot, 0)

        let afterReadGate = EditorTestBarrier()
        await repository.blockNextSnapshot(on: afterReadGate)
        let afterReadTask = Task {
            try await ConfigurationEditorSession.open(
                editor: .anisette,
                configuration: service,
                scope: fixture.scope,
                context: fixture.context
            )
        }
        await afterReadGate.waitUntilPaused()
        afterReadTask.cancel()
        await afterReadGate.release()
        do {
            _ = try await afterReadTask.value
            XCTFail("Cancellation after the snapshot read must prevent projection delivery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let commitsAfterCancellation = await repository.commitAttempts()
        XCTAssertEqual(commitsAfterCancellation, 0)
    }

    func testSaveRequiresExactM02AuthorizationAndKeepsSavedVersusActiveStateSeparate() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, owner) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.updateInteractive(field: .anisetteClientInfo, value: "approved-client")
        let state = await session.state()
        XCTAssertTrue(state.changePlan.requiresExplicitAuthorization)

        do {
            _ = try await session.save()
            XCTFail("The editor must not create or imply owner authorization.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.domain, .authorization)
            XCTAssertEqual(failure.code, .userRejected)
        }
        let commitsBeforeAuthorization = await repository.commitAttempts()
        let snapshotBeforeAuthorization = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(commitsBeforeAuthorization, 0)
        XCTAssertEqual(snapshotBeforeAuthorization, fixture.initialSnapshot)

        let authorized = try fixture.authorize(state.changePlan)
        let result = try await session.save(authorizedPlan: authorized)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, fixture.initialSnapshot.revision.rawValue + 1)
        XCTAssertEqual(result.status, .effectsPending)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.savedSnapshot.setting(try SettingID("SET-012"))?.value.stringValue, "approved-client")
        let committedCount = await repository.commitAttempts()
        let ownerSteps = await owner.steps()
        XCTAssertEqual(committedCount, 1)
        XCTAssertEqual(ownerSteps, [.drain, .apply])
        let closed = await session.state()
        XCTAssertTrue(closed.isClosed)
        XCTAssertEqual(closed.savedSnapshotID, result.savedSnapshot.id)
        XCTAssertEqual(closed.applyStatus, .effectsPending)
        XCTAssertTrue(String(describing: result).contains("<redacted>"))
        XCTAssertFalse(String(reflecting: result).contains("approved-client"))
    }

    func testGeneratedSideSignResetPresentationPreservesResetAction() async throws {
        let fixture = try EditorFixture(editor: .sideSign)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .sideSign,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let reset = try await session.resetCandidate()
        XCTAssertEqual(reset.candidate.entries.count, 10)
        XCTAssertTrue(reset.candidate.entries.allSatisfy { $0.action == .reset })
        XCTAssertNotNil(reset.rawJSONText)

        let decoded = try await session.decodeRawJSON()
        XCTAssertEqual(decoded.candidate, reset.candidate)
        XCTAssertTrue(decoded.candidate.entries.allSatisfy { $0.action == .reset })
        XCTAssertEqual(decoded.baseSnapshotID, fixture.initialSnapshot.id)
        let stored = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(stored, fixture.initialSnapshot)
        let commits = await repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testGeneratedSideSignResetCanSaveInRawJSONModeThroughM02() async throws {
        let fixture = try EditorFixture(editor: .sideSign)
        let (service, repository, owner) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .sideSign,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let reset = try await session.resetCandidate()
        XCTAssertTrue(reset.candidate.entries.allSatisfy { $0.action == .reset })

        do {
            let result = try await session.save(authorizedPlan: fixture.authorize(reset.changePlan))
            XCTAssertEqual(result.savedSnapshot.revision.rawValue, fixture.initialSnapshot.revision.rawValue + 1)
            XCTAssertEqual(result.savedSnapshot.settings, fixture.initialSnapshot.settings)
            let stored = try await repository.snapshot(fixture.scope)
            XCTAssertEqual(stored, result.savedSnapshot)
            XCTAssertNotNil(result.savedSnapshot.setting(try SettingID("SET-119"))?.value.stringValue)
            let ownerSteps = await owner.steps()
            XCTAssertEqual(ownerSteps, [])
        } catch let failure as Failure {
            XCTFail("A generated reset representation must retain its exact candidate through the M02 writer; got \(failure.code).")
        }
    }

    func testAnisetteAbsentDefaultResetIsLosslessAcrossBothPresentationModes() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, owner) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )

        let reset = try await session.resetCandidate()
        XCTAssertEqual(reset.candidate.entries.first(where: { $0.identifier == "SET-012" })?.action,
                       .reset)
        let raw = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        XCTAssertEqual(raw.candidate, reset.candidate)
        let renderedReset = try XCTUnwrap(raw.rawJSONText)
        let renderedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(renderedReset.utf8)) as? [String: Any]
        )
        XCTAssertTrue(renderedObject.isEmpty)
        let decoded = try await session.decodeRawJSON()
        XCTAssertEqual(decoded.candidate, reset.candidate)
        let result = try await session.save(authorizedPlan: fixture.authorize(decoded.changePlan))
        XCTAssertNil(result.savedSnapshot.setting(try SettingID("SET-012")))
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, fixture.initialSnapshot.revision.rawValue + 1)
        let ownerSteps = await owner.steps()
        let stored = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(ownerSteps, [.drain, .apply])
        XCTAssertEqual(stored, result.savedSnapshot)
    }

    func testGeneratedSideSignResetBecomesExplicitDefaultOnlyAfterUserEditsRawText() async throws {
        let fixture = try EditorFixture(editor: .sideSign)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .sideSign,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let reset = try await session.resetCandidate()
        let generatedText = try XCTUnwrap(reset.rawJSONText)
        XCTAssertEqual(reset.candidate.entries.first(where: { $0.identifier == "SET-115" })?.action,
                       .reset)

        _ = try await session.editRawJSON(generatedText)
        let explicit = try await session.decodeRawJSON()
        XCTAssertEqual(explicit.candidate.entries.first(where: { $0.identifier == "SET-115" })?.action,
                       .set(.string("iCloud")))
        XCTAssertNotEqual(explicit.candidate, reset.candidate)
        let stored = try await repository.snapshot(fixture.scope)
        let commits = await repository.commitAttempts()
        XCTAssertEqual(stored, fixture.initialSnapshot)
        XCTAssertEqual(commits, 0)
    }

    func testRepeatedRawModeSelectionPreservesPendingTextAndAcceptedCandidate() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            let fixture = try EditorFixture(editor: editor)
            let (service, repository, owner) = try fixture.makeService()
            let session = try await ConfigurationEditorSession.open(
                editor: editor,
                configuration: service,
                scope: fixture.scope,
                context: fixture.context
            )
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
            let beforeEdit = await session.state()
            let text: String
            switch editor {
            case .anisette: text = #"{"clientInfo":"pending-canary"}"#
            case .sideSign: text = try XCTUnwrap(String(data: EditorFixture.sideSignJSON(service: "pending-canary"), encoding: .utf8))
            }
            let pending = try await session.editRawJSON(text)
            let repeated = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)

            XCTAssertEqual(repeated.viewMode, .rawJSON)
            XCTAssertEqual(repeated.rawJSONText, text)
            XCTAssertEqual(repeated.candidate, beforeEdit.candidate)
            XCTAssertEqual(repeated.baseSnapshotID, beforeEdit.baseSnapshotID)
            let stored = try await repository.snapshot(fixture.scope)
            let commits = await repository.commitAttempts()
            let ownerSteps = await owner.steps()
            XCTAssertEqual(stored, fixture.initialSnapshot)
            XCTAssertEqual(commits, 0)
            XCTAssertTrue(ownerSteps.isEmpty)
            XCTAssertEqual(pending.rawJSONText, text)
        }
    }

    func testInteractiveToRawSwitchKeepsAcceptedUnsavedEditsForBothEditors() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            let fixture = try EditorFixture(editor: editor)
            let (service, repository, owner) = try fixture.makeService()
            let session = try await ConfigurationEditorSession.open(
                editor: editor,
                configuration: service,
                scope: fixture.scope,
                context: fixture.context
            )
            let field: ConfigurationEditorField = editor == .anisette
                ? .anisetteClientInfo
                : .sideSignGrandSlamService
            let settingID = editor == .anisette ? "SET-012" : "SET-115"
            let edited = try await session.updateInteractive(field: field, value: "interactive-unsaved-canary")
            let raw = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)

            XCTAssertEqual(raw.candidate, edited.candidate)
            XCTAssertEqual(raw.baseSnapshotID, fixture.initialSnapshot.id)
            XCTAssertEqual(raw.candidate.entries.first(where: { $0.identifier == settingID })?.action,
                           .set(.string("interactive-unsaved-canary")))
            XCTAssertNotNil(raw.rawJSONText)
            let stored = try await repository.snapshot(fixture.scope)
            let commits = await repository.commitAttempts()
            let ownerSteps = await owner.steps()
            XCTAssertEqual(stored, fixture.initialSnapshot)
            XCTAssertEqual(commits, 0)
            XCTAssertTrue(ownerSteps.isEmpty)
        }
    }

    func testRawToInteractiveRejectsIncompleteThenAcceptsValidPendingInputForBothEditors() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            let fixture = try EditorFixture(editor: editor)
            let (service, repository, owner) = try fixture.makeService()
            let session = try await ConfigurationEditorSession.open(
                editor: editor,
                configuration: service,
                scope: fixture.scope,
                context: fixture.context
            )
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
            let before = await session.state()
            let invalid = editor == .anisette ? #"{"clientInfo":"incomplete""# : #"{"grandSlam":{"service":"incomplete"}"#
            _ = try await session.editRawJSON(invalid)
            do {
                _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.interactive.rawValue)
                XCTFail("Incomplete raw input must keep the user in Raw JSON mode.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .invalidInput)
            }
            let rejected = await session.state()
            XCTAssertEqual(rejected.viewMode, .rawJSON)
            XCTAssertEqual(rejected.rawJSONText, invalid)
            XCTAssertEqual(rejected.candidate, before.candidate)
            XCTAssertEqual(rejected.baseSnapshotID, before.baseSnapshotID)

            let valid = editor == .anisette
                ? Data(#"{"clientInfo":"accepted-after-correction"}"#.utf8)
                : try EditorFixture.sideSignJSON(service: "accepted-after-correction")
            let validText = try XCTUnwrap(String(data: valid, encoding: .utf8))
            _ = try await session.editRawJSON(validText)
            let accepted = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.interactive.rawValue)
            let settingID = editor == .anisette ? "SET-012" : "SET-115"
            XCTAssertEqual(accepted.viewMode, .interactive)
            XCTAssertNil(accepted.rawJSONText)
            XCTAssertEqual(accepted.candidate.entries.first(where: { $0.identifier == settingID })?.action,
                           .set(.string("accepted-after-correction")))
            XCTAssertEqual(accepted.baseSnapshotID, fixture.initialSnapshot.id)
            let stored = try await repository.snapshot(fixture.scope)
            let commits = await repository.commitAttempts()
            let ownerSteps = await owner.steps()
            XCTAssertEqual(stored, fixture.initialSnapshot)
            XCTAssertEqual(commits, 0)
            XCTAssertTrue(ownerSteps.isEmpty)
        }
    }

    func testSuccessfulRawPresentationSerializationIsReadOnlyAndAllowlisted() async throws {
        let sideSignJSON = try EditorFixture.sideSignJSON(service: "synthetic-sidesign-private")
        let sideSignText = try XCTUnwrap(String(data: sideSignJSON, encoding: .utf8))
        let cases: [(ConfigurationEditorKind, String)] = [
            (.anisette, #"{"clientInfo":"synthetic-anisette-private"}"#),
            (.sideSign, sideSignText)
        ]
        for (editor, input) in cases {
            let fixture = try EditorFixture(editor: editor)
            let (service, repository, owner) = try fixture.makeService()
            let session = try await ConfigurationEditorSession.open(
                editor: editor,
                configuration: service,
                scope: fixture.scope,
                context: fixture.context
            )
            let before = await session.state()
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
            let presentation = try await session.rawJSONForPresentation()
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(presentation.utf8)) as? [String: Any])
            switch editor {
            case .anisette:
                XCTAssertEqual(Set(object.keys), ["clientInfo"])
            case .sideSign:
                XCTAssertEqual(Set(object.keys), ["grandSlam", "appleAuth", "developerServices"])
            }

            let imported = try await session.importRawJSON(Data(input.utf8))
            let accepted = imported.candidate
            let afterPresentation = try await session.rawJSONForPresentation()
            let stateAfterPresentation = await session.state()
            let stored = try await repository.snapshot(fixture.scope)
            let commits = await repository.commitAttempts()
            let ownerSteps = await owner.steps()
            XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(afterPresentation.utf8)) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: Data(input.utf8)) as? NSDictionary)
            XCTAssertEqual(stateAfterPresentation.candidate, accepted)
            XCTAssertEqual(stateAfterPresentation.baseSnapshotID, before.baseSnapshotID)
            XCTAssertEqual(stored, fixture.initialSnapshot)
            XCTAssertEqual(commits, 0)
            XCTAssertTrue(ownerSteps.isEmpty)
            XCTAssertFalse(String(describing: imported).contains("synthetic-anisette-private"))
            XCTAssertFalse(String(reflecting: imported).contains("synthetic-sidesign-private"))
        }
    }

    func testRawPresentationSerializationExcludesUnvalidatedPendingBuffers() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            let fixture = try EditorFixture(editor: editor)
            let (service, repository, owner) = try fixture.makeService()
            let session = try await ConfigurationEditorSession.open(
                editor: editor,
                configuration: service,
                scope: fixture.scope,
                context: fixture.context
            )
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
            let accepted = await session.state()
            let acceptedPresentation = try await session.rawJSONForPresentation()
            let validPending = editor == .anisette
                ? #"{"clientInfo":"valid-pending-private"}"#
                : try XCTUnwrap(String(data: EditorFixture.sideSignJSON(service: "valid-pending-private"), encoding: .utf8))
            _ = try await session.editRawJSON(validPending)
            let afterValidPending = try await session.rawJSONForPresentation()
            let stateAfterValidPending = await session.state()
            XCTAssertEqual(afterValidPending, acceptedPresentation)
            XCTAssertEqual(stateAfterValidPending.candidate, accepted.candidate)

            let invalidPending = #"{"privateUnknownKey":"invalid-pending-private"}"#
            _ = try await session.editRawJSON(invalidPending)
            let afterInvalidPending = try await session.rawJSONForPresentation()
            let stateAfterInvalidPending = await session.state()
            XCTAssertEqual(afterInvalidPending, acceptedPresentation)
            XCTAssertEqual(stateAfterInvalidPending.rawJSONText, invalidPending)
            XCTAssertEqual(stateAfterInvalidPending.candidate, accepted.candidate)
            XCTAssertFalse(String(describing: stateAfterInvalidPending).contains("invalid-pending-private"))
            XCTAssertFalse(String(reflecting: stateAfterInvalidPending).contains("invalid-pending-private"))
            let stored = try await repository.snapshot(fixture.scope)
            let commits = await repository.commitAttempts()
            let ownerSteps = await owner.steps()
            XCTAssertEqual(stored, fixture.initialSnapshot)
            XCTAssertEqual(commits, 0)
            XCTAssertTrue(ownerSteps.isEmpty)
        }
    }

    func testResetAndSuccessfulImportExplicitlyReplacePendingRawBuffer() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        _ = try await session.editRawJSON(#"{"clientInfo":"pending-before-reset"}"#)
        let reset = try await session.resetCandidate()
        let renderedReset = try XCTUnwrap(reset.rawJSONText)
        let renderedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(renderedReset.utf8)) as? [String: Any]
        )
        XCTAssertTrue(renderedObject.isEmpty)
        XCTAssertEqual(reset.candidate.entries.first(where: { $0.identifier == "SET-012" })?.action, .reset)

        _ = try await session.editRawJSON(#"{"clientInfo":"pending-before-import"}"#)
        let imported = try await session.importRawJSON(Data(#"{"userAgent":"imported-agent"}"#.utf8))
        XCTAssertEqual(imported.rawJSONText, #"{"userAgent":"imported-agent"}"#)
        XCTAssertEqual(imported.candidate.entries.first(where: { $0.identifier == "SET-012" })?.action, .reset)
        XCTAssertEqual(imported.candidate.entries.first(where: { $0.identifier == "SET-013" })?.action,
                       .set(.string("imported-agent")))

        let accepted = imported.candidate
        _ = try await session.editRawJSON(#"{"clientInfo":"pending-before-invalid-import"}"#)
        do {
            _ = try await session.importRawJSON(Data(#"{"unknownPrivateKey":"private-sentinel"}"#.utf8))
            XCTFail("An invalid import cannot replace pending text or accepted state.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let after = await session.state()
        XCTAssertEqual(after.candidate, accepted)
        XCTAssertEqual(after.rawJSONText, #"{"clientInfo":"pending-before-invalid-import"}"#)
        let stored = try await repository.snapshot(fixture.scope)
        let commits = await repository.commitAttempts()
        XCTAssertEqual(stored, fixture.initialSnapshot)
        XCTAssertEqual(commits, 0)
    }

    func testRawToInteractiveAcceptsValidPendingEditsBeforeChangingMode() async throws {
        let fixture = try EditorFixture(editor: .sideSign)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .sideSign,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let originalCandidate = await session.state().candidate
        let pendingJSON = try EditorFixture.sideSignJSON(service: "pending-valid-service")
        let pendingText = try XCTUnwrap(String(data: pendingJSON, encoding: .utf8))
        _ = try await session.editRawJSON(pendingText)

        let transitioned = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.interactive.rawValue)
        XCTAssertEqual(transitioned.viewMode, .interactive)
        XCTAssertNil(transitioned.rawJSONText)
        XCTAssertNotEqual(transitioned.candidate, originalCandidate)
        XCTAssertEqual(
            transitioned.candidate.entries.first(where: { $0.identifier == "SET-115" })?.action,
            .set(.string("pending-valid-service"))
        )
        XCTAssertEqual(transitioned.baseSnapshotID, fixture.initialSnapshot.id)
        let stored = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(stored, fixture.initialSnapshot)
        let commits = await repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testRawToInteractiveRejectsInvalidPendingEditsAndRetainsBuffer() async throws {
        let fixture = try EditorFixture(editor: .sideSign)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .sideSign,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let before = await session.state()
        let invalidText = "{\"grandSlam\":{}}"
        _ = try await session.editRawJSON(invalidText)

        do {
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.interactive.rawValue)
            XCTFail("An invalid pending raw buffer must prevent the mode transition.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let after = await session.state()
        XCTAssertEqual(after.viewMode, .rawJSON)
        XCTAssertEqual(after.rawJSONText, invalidText)
        XCTAssertEqual(after.candidate, before.candidate)
        XCTAssertEqual(after.baseSnapshotID, before.baseSnapshotID)
        let stored = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(stored, fixture.initialSnapshot)
        let commits = await repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testRawSaveDoesNotImplicitlyAcceptUndecodedPendingEdit() async throws {
        let fixture = try EditorFixture(editor: .anisette)
        let (service, repository, _) = try fixture.makeService()
        let session = try await ConfigurationEditorSession.open(
            editor: .anisette,
            configuration: service,
            scope: fixture.scope,
            context: fixture.context
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let before = await session.state()
        _ = try await session.editRawJSON(#"{"clientInfo":"not-yet-accepted"}"#)

        do {
            _ = try await session.save(authorizedPlan: fixture.authorize(before.changePlan))
            XCTFail("Saving must not implicitly accept unvalidated raw edits.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let after = await session.state()
        XCTAssertEqual(after.candidate, before.candidate)
        let stored = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(stored, fixture.initialSnapshot)
        let commits = await repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }
}

private struct EditorFixture {
    let editor: ConfigurationEditorKind
    let now: Date
    let scope: SettingScope
    let generations: ContextGenerations
    let schema: SettingSchema
    let descriptors: [SettingDescriptor]
    let initialSnapshot: ConfigSnapshot
    let context: FrozenContext

    init(editor: ConfigurationEditorKind) throws {
        self.editor = editor
        now = Date(timeIntervalSince1970: 1_800_000_000)
        let installationID = InstallationID(rawValue: Self.uuid(1))
        let accountID = AccountID(rawValue: Self.uuid(2))
        switch editor {
        case .anisette:
            scope = try SettingScope(
                installationID: installationID,
                accountID: accountID,
                providerID: ProviderID(rawValue: "anisette")
            )
            descriptors = try ProviderSettings.configurationDescriptors().filter {
                (12...20).contains(Int($0.id.rawValue.dropFirst(4)) ?? -1)
            }
        case .sideSign:
            scope = try SettingScope(installationID: installationID, accountID: accountID)
            descriptors = try AppleheadersSettings.configurationDescriptors()
        }
        schema = try SettingSchema(descriptors: descriptors)
        generations = ContextGenerations(account: AccountGeneration(rawValue: 3))
        let snapshotID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: SettingSchema.v1Version,
            revision: ConfigurationRevision(rawValue: 4)
        )
        let settings: [ConfigurationSetting]
        switch editor {
        case .anisette:
            settings = [ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-012"), scope: scope),
                value: try SettingValue(string: "existing-client"),
                businessOwner: .anisette
            )]
        case .sideSign:
            let currentDescriptors = descriptors
            let currentScope = scope
            settings = currentDescriptors.compactMap { descriptor in
                guard case .value(let value) = descriptor.effectiveDefault else { return nil }
                return ConfigurationSetting(
                    identity: SettingIdentity(id: descriptor.id, scope: currentScope),
                    value: value,
                    businessOwner: descriptor.businessOwner
                )
            }
        }
        initialSnapshot = try ConfigSnapshot(id: snapshotID, scope: scope, settings: settings)
        context = try Self.makeContext(
            scope: scope,
            revision: initialSnapshot.revision,
            generations: generations,
            now: now,
            deadline: now.addingTimeInterval(300)
        )
    }

    func context(
        for scope: SettingScope,
        revision: ConfigurationRevision,
        deadline: Date? = nil
    ) throws -> FrozenContext {
        try Self.makeContext(
            scope: scope,
            revision: revision,
            generations: generations,
            now: now,
            deadline: deadline ?? now.addingTimeInterval(300)
        )
    }

    func makeService(
        repository: EditorConfigurationRepository? = nil,
        clockDate: Date? = nil
    ) throws -> (ConfigurationService, EditorConfigurationRepository, EditorRecordingOwner) {
        let repository = repository ?? EditorConfigurationRepository(
            initial: initialSnapshot,
            schema: schema,
            generations: generations,
            now: now
        )
        let owner = EditorRecordingOwner()
        let ownerModule: ConfigurationModule = editor == .anisette ? .anisette : .accounts
        let service = try ConfigurationService(
            repository: repository,
            schema: schema,
            ownerPorts: [.init(owner: ownerModule, port: owner)],
            clock: EditorClock(date: clockDate ?? now)
        )
        return (service, repository, owner)
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let attemptID = AttemptID(rawValue: plan.id)
        let decisionID = DecisionID(rawValue: Self.uuid(90))
        let request = try DecisionRequest(
            id: decisionID,
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: attemptID,
            generations: generations,
            choice: .approve
        )
        let validationContext = DecisionValidationContext(
            operationID: request.operationID,
            attemptID: attemptID,
            generations: generations
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: validationContext,
            at: MonotonicInstant(uptimeNanoseconds: 100),
            expiresAt: now.addingTimeInterval(30)
        )
        return try plan.authorizing(authorization, at: now)
    }

    static func sideSignJSON(service: String) throws -> Data {
        let appIDKey = String(repeating: "0123456789abcdef", count: 4)
        let object: [String: Any] = [
            "grandSlam": [
                "service": service,
                "headerVersion": "1.0.1",
                "authApp": "com.example.auth",
                "userAgent": "private-grand-slam-agent"
            ],
            "appleAuth": [
                "appIDKey": appIDKey,
                "userAgent": "private-apple-agent"
            ],
            "developerServices": [
                "clientID": "private-client-id",
                "protocolVersion": "QH65B2",
                "servicesProtocolVersion": "v1",
                "userAgent": "private-developer-agent"
            ]
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func makeContext(
        scope: SettingScope,
        revision: ConfigurationRevision,
        generations: ContextGenerations,
        now: Date,
        deadline: Date
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: uuid(5)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline),
            interactionPolicy: .foreground
        )
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private actor EditorConfigurationRepository: ConfigurationPort {
    private var current: ConfigSnapshot
    private let schema: SettingSchema
    private var generations: ContextGenerations
    private let now: Date
    private var proposedSnapshots: [UUID: ConfigSnapshot] = [:]
    private var previewSequence: UInt8 = 1
    private var snapshotReadCount = 0
    private var commitCount = 0
    private var snapshotBarrier: EditorTestBarrier?

    init(initial: ConfigSnapshot, schema: SettingSchema, generations: ContextGenerations, now: Date) {
        current = initial
        self.schema = schema
        self.generations = generations
        self.now = now
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        snapshotReadCount += 1
        if let snapshotBarrier {
            await snapshotBarrier.pause()
            self.snapshotBarrier = nil
        }
        guard scope == current.scope else { throw Self.failure(.staleGeneration) }
        guard schema.validateSnapshot(current).isEmpty else { throw Self.failure(.invalidInput) }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        guard current.id == draft.baseSnapshotID,
              expectedRevision == current.revision.rawValue,
              draft.context.generations == generations else {
            throw Self.failure(.staleGeneration)
        }
        let entries = try draft.changes.map { change -> SettingCandidateEntry in
            let action: SettingCandidateAction
            switch change.action {
            case .set(let value): action = .set(try SettingCandidateValue(settingValue: value))
            case .reset: action = .reset
            }
            return try SettingCandidateEntry(identifier: change.identity.id.rawValue, action: action)
        }
        let candidate = try ConfigurationCandidate(
            schemaVersion: draft.baseSnapshotID.schemaVersion,
            scope: draft.scope,
            baseSnapshotID: draft.baseSnapshotID,
            context: draft.context,
            entries: entries
        )
        let schemaValidation = try schema.validate(
            candidate,
            against: current,
            expectedRevision: expectedRevision,
            currentGenerations: generations,
            at: now
        )
        guard schemaValidation.isValid,
              let proposed = schemaValidation.proposedSnapshot else {
            throw Self.failure(.invalidInput)
        }
        let definitions = Dictionary(uniqueKeysWithValues: schema.registry.descriptors.map {
            ($0.id, $0.definition)
        })
        let validation = try draft.validate(
            against: current,
            definitions: definitions,
            expectedRevision: expectedRevision,
            currentGenerations: generations,
            at: now
        )
        let id = EditorFixture.uuid(previewSequence)
        previewSequence &+= 1
        let plan = try ChangePlan(id: id, validation: validation)
        proposedSnapshots[id] = proposed
        return plan
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        commitCount += 1
        guard current.id == plan.baseSnapshotID,
              generations == plan.validation.context.generations,
              let proposed = proposedSnapshots[plan.id],
              proposed.id == plan.proposedSnapshotID else {
            throw Self.failure(.staleGeneration)
        }
        try plan.validateForCommit(current: current, currentGenerations: generations, at: now)
        current = proposed
        return current
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw Self.failure(.unavailable)
    }

    func replaceGenerations(_ next: ContextGenerations) { generations = next }
    func blockNextSnapshot(on barrier: EditorTestBarrier) { snapshotBarrier = barrier }
    func snapshotReads() -> Int { snapshotReadCount }
    func commitAttempts() -> Int { commitCount }

    fileprivate static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(
            domain: code == .unavailable ? .configuration : .configuration,
            code: code,
            phase: .validating,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .repairConfiguration
        ))
    }
}

private actor EditorRecordingOwner: ConfigurationOwnerTransitionPort {
    private var recorded: [EditorOwnerStep] = []

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { recorded.append(.drain) }
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws { recorded.append(.apply) }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { recorded.append(.restart) }
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        recorded.append(.reprobe)
        throw EditorConfigurationRepository.failure(.unavailable)
    }
    func steps() -> [EditorOwnerStep] { recorded }
}

private enum EditorOwnerStep: Equatable {
    case drain
    case apply
    case restart
    case reprobe
}

private struct EditorClock: ConfigurationWorkflowClock {
    let date: Date
    func now() -> Date { date }
}

private actor EditorTestBarrier {
    private var paused = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        paused = true
        let currentWaiters = waiters
        waiters.removeAll()
        currentWaiters.forEach { $0.resume() }
        await withCheckedContinuation { pauseContinuation = $0 }
    }

    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        pauseContinuation?.resume()
        pauseContinuation = nil
    }
}
