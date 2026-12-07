import Combine
import Foundation
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#endif
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStore

@MainActor
final class BSTAPP0017Tests: XCTestCase {
    func testSelectionRetainedAcrossRegistryReplacementCannotSelectOldRow() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let owner = FakeProviderPreparation(initialObservation: try fixture.observation(revision: 1))
        let model = try fixture.model(preparation: owner)
        await model.appear()
        await waitForRegistry(model, revision: 1)

        let retainedRow = fixture.savedRow
        let retainedSelectionAction = model.providerSelectionAction(for: retainedRow)
        let replacement = try fixture.row(
            id: retainedRow.id, name: "Replacement", endpoint: "https://replacement.example/acquire"
        )
        let replacementObservation = ProviderRegistryObservation(
            savedID: try fixture.registryID(revision: 2),
            savedRows: try ProviderRegistrySnapshot(entries: [replacement]),
            refresh: .offline,
            lastGood: nil
        )
        await owner.emit(replacementObservation)
        await waitForRegistry(model, revision: 2)

        retainedSelectionAction()

        XCTAssertNil(model.selectedRowID, "An old row must not replace the current presentation selection")
        XCTAssertNil(model.editorState)
    }

    func testRegistryEditRetainedAcrossRowReplacementCannotChangeNewRow() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let owner = FakeProviderPreparation(initialObservation: try fixture.observation(revision: 1))
        let model = try fixture.model(preparation: owner)
        await model.appear()
        await waitForRegistry(model, revision: 1)
        let retainedRow = fixture.savedRow
        let retainedActions = try XCTUnwrap(model.registryRowActions(for: retainedRow))

        let replacement = try fixture.row(
            id: retainedRow.id, name: "Replacement", endpoint: "https://replacement.example/acquire"
        )
        await owner.emit(ProviderRegistryObservation(
            savedID: try fixture.registryID(revision: 2),
            savedRows: try ProviderRegistrySnapshot(entries: [replacement]),
            refresh: .offline,
            lastGood: nil
        ))
        await waitForRegistry(model, revision: 2)

        retainedActions.setName("stale callback")
        retainedActions.setEndpoint("https://stale.example/acquire")
        retainedActions.setHidden(true)
        retainedActions.remove()

        XCTAssertEqual(model.registryDraft, [replacement])
        XCTAssertTrue(model.registryNameEdits.isEmpty)
        XCTAssertTrue(model.registryEndpointEdits.isEmpty)
        XCTAssertTrue(model.registryHiddenEdits.isEmpty)
    }

    func testOldConfirmationActionCannotSubmitReplacementTransitionPreview() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let observation = try fixture.observation(revision: 1)
        let selection = AnisetteSelection.remote(
            rowID: fixture.savedRow.id, providerID: fixture.savedRow.bridgedProviderID
        )
        let owner = FakeProviderPreparation(
            initialObservation: observation,
            status: fixture.runtimeStatus(observation: observation, selection: selection, requiresDrain: true),
            disclosureRow: fixture.savedRow
        )
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: fixture.savedRow)
        model.previewProviderChange()
        await waitForTransitionPreview(model)
        let firstPreview = try XCTUnwrap(model.transitionPreview)

        // Retain the exact action factory used by the SwiftUI confirmation button.
        let retainedConfirmation = model.transitionConfirmationAction(for: firstPreview)
        model.previewProviderChange()
        for _ in 0..<200 {
            if let current = model.transitionPreview, current.intent != firstPreview.intent { break }
            await Task.yield()
        }
        let replacementPreview = try XCTUnwrap(model.transitionPreview)
        XCTAssertNotEqual(replacementPreview.intent, firstPreview.intent)

        retainedConfirmation()
        XCTAssertNil(model.transitionState)
        let submissions = await owner.submitCount()
        XCTAssertEqual(submissions, 0, "The retained control must not submit a replacement preview")
    }

    func testConfirmationRejectsAlteredPreviewWithReusedIdentity() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let observation = try fixture.observation(revision: 1)
        let selection = AnisetteSelection.remote(
            rowID: fixture.savedRow.id, providerID: fixture.savedRow.bridgedProviderID
        )
        let owner = FakeProviderPreparation(
            initialObservation: observation,
            status: fixture.runtimeStatus(observation: observation, selection: selection, requiresDrain: true),
            disclosureRow: fixture.savedRow
        )
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: fixture.savedRow)
        model.previewProviderChange()
        await waitForTransitionPreview(model)
        let accepted = try XCTUnwrap(model.transitionPreview)

        let alteredStatus = ProviderRuntimeStatus(
            scope: accepted.status.scope,
            revision: accepted.status.revision,
            generations: accepted.status.generations,
            selection: accepted.status.selection,
            availability: accepted.status.availability,
            localCapability: accepted.status.localCapability,
            endpointDigest: accepted.status.endpointDigest,
            registryID: accepted.status.registryID,
            requiresDrain: false
        )
        let altered = ProviderTransitionPreview(
            id: accepted.id,
            intent: accepted.intent,
            status: alteredStatus,
            disclosure: accepted.disclosure
        )
        XCTAssertEqual(altered.id, accepted.id)
        XCTAssertEqual(altered.intent, accepted.intent)
        XCTAssertNotEqual(altered, accepted)

        model.transitionConfirmationAction(for: altered)()
        for _ in 0..<200 {
            if await owner.submitCount() > 0 { break }
            await Task.yield()
        }
        XCTAssertNil(model.transitionState)
        let submissions = await owner.submitCount()
        XCTAssertEqual(submissions, 0, "A changed transition preview must not reuse the accepted identity")
    }

    func testProviderSwitchPromptsBeforeDiscardingUnvalidatedRawInput() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let secondRow = try fixture.row(
            id: Self.uuid(4), name: "Second", endpoint: "https://second.example/acquire"
        )
        let initial = ProviderRegistryObservation(
            savedID: try fixture.registryID(revision: 1),
            savedRows: try ProviderRegistrySnapshot(entries: [fixture.savedRow, secondRow]),
            refresh: .offline,
            lastGood: nil
        )
        let owner = FakeProviderPreparation(initialObservation: initial)
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: fixture.savedRow)
        model.setEditorMode(.rawJSON)
        await waitForEditorMode(model, .rawJSON)
        model.editRawJSON("{ invalid input")

        let retainedSelectionAction = model.providerSelectionAction(for: secondRow)
        retainedSelectionAction()

        XCTAssertEqual(model.pendingDiscardRowID, secondRow.id)
        XCTAssertEqual(model.rawJSONBuffer, "{ invalid input")
        XCTAssertEqual(model.selectedRowID, fixture.savedRow.id)
        XCTAssertTrue(model.rawJSONNeedsValidation)
    }
    func testOutOfOrderRegistryRegistrationKeepsLatestStartAndIgnoresOldStreamEvents() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let owner = FakeProviderPreparation(
            initialObservation: try fixture.observation(revision: 1),
            delayedObservationRequests: [1, 2]
        )
        let model = try fixture.model(preparation: owner)

        let olderAppearance = Task { await model.appear() }
        await owner.waitForObservationRequest(1)
        let latestAppearance = Task { await model.appear() }
        await owner.waitForObservationRequest(2)

        await owner.releaseObservationRequest(2)
        await latestAppearance.value
        await waitForRegistry(model, revision: 1)

        await owner.releaseObservationRequest(1)
        await olderAppearance.value
        await owner.emit(try fixture.observation(revision: 4), toRegistration: 1)
        await owner.finishRegistryObservation(registration: 1)
        await owner.emit(try fixture.observation(revision: 3), toRegistration: 2)
        await waitForRegistry(model, revision: 3)

        XCTAssertFalse(model.registryUnavailable)
        XCTAssertEqual(model.registryObservation?.savedID.revision.rawValue, 3)
    }

    func testDisappearInvalidatesSuspendedRegistryRegistrationImmediately() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let owner = FakeProviderPreparation(
            initialObservation: try fixture.observation(revision: 1),
            delayedObservationRequests: [1]
        )
        let model = try fixture.model(preparation: owner)

        let staleAppearance = Task { await model.appear() }
        await owner.waitForObservationRequest(1)
        model.disappear()
        await owner.releaseObservationRequest(1)
        await staleAppearance.value
        XCTAssertNil(model.registryObservation)

        await model.appear()
        await waitForRegistry(model, revision: 1)
        await owner.emit(try fixture.observation(revision: 2), toRegistration: 1)
        await owner.finishRegistryObservation(registration: 1)
        await owner.emit(try fixture.observation(revision: 3), toRegistration: 2)
        await waitForRegistry(model, revision: 3)
        XCTAssertFalse(model.registryUnavailable)
    }

    func testOutOfOrderConfigurationObservationRegistrationCannotReplaceCurrentEditor() async throws {
        let editor = try ProviderSettingsEditorFixture()
        await editor.repository.delayObservationRequests([1, 2])
        let owner = FakeProviderPreparation(
            initialObservation: try editor.presentation.observation(revision: 1)
        )
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await model.appear()
        await waitForRegistry(model, revision: 1)

        model.selectProvider(editor.presentation.savedRow)
        await editor.repository.waitForObservationRequest(1)
        model.selectProvider(editor.presentation.savedRow)
        await editor.repository.waitForObservationRequest(2)

        await editor.repository.releaseObservationRequest(2)
        try await editor.repository.advanceRevision()
        await waitForEditorRevision(model, rawValue: 2)

        await editor.repository.releaseObservationRequest(1)
        await editor.repository.finishObservation(1)
        try await editor.repository.advanceRevision()
        await waitForEditorRevision(model, rawValue: 3)

        XCTAssertTrue(model.editorStale)
        XCTAssertFalse(model.editorObservationUnavailable)
        XCTAssertEqual(model.editorState?.baseSnapshotID.revision.rawValue, 1)
        let commitAttempts = await editor.repository.commitAttempts()
        XCTAssertEqual(commitAttempts, 0)
    }

    func testOfflineRegistryKeepsSavedRowsSeparateFromRefreshedCandidate() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let refreshedRow = try fixture.row(
            id: Self.uuid(2), name: "Refreshed", endpoint: "https://refresh.example/list"
        )
        let savedID = try fixture.registryID(revision: 1)
        let observation = ProviderRegistryObservation(
            savedID: savedID,
            savedRows: try ProviderRegistrySnapshot(entries: [fixture.savedRow]),
            refresh: .offline,
            lastGood: ProviderListCandidate(
                registryID: savedID,
                rows: try ProviderRegistrySnapshot(entries: [refreshedRow])
            )
        )
        let owner = FakeProviderPreparation(initialObservation: observation)
        let model = try fixture.model(preparation: owner)

        await model.appear()
        await waitForRegistry(model, revision: 1)
        XCTAssertTrue(model.serverListRefreshDescription.contains("offline"))
        XCTAssertEqual(model.savedRows, [fixture.savedRow])

        model.stageRefreshedServerList()

        XCTAssertEqual(model.registryDraft, [refreshedRow])
        XCTAssertEqual(model.savedRows, [fixture.savedRow])
        XCTAssertEqual(model.registryObservation?.lastGood?.rows.entries, [refreshedRow])
        let previewCount = await owner.previewCount()
        let submitCount = await owner.submitCount()
        XCTAssertEqual(previewCount, 0)
        XCTAssertEqual(submitCount, 0)
    }

    func testOlderRegistryObservationCannotReplaceNewerSavedRevision() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let initial = try fixture.observation(revision: 1)
        let owner = FakeProviderPreparation(initialObservation: initial)
        let model = try fixture.model(preparation: owner)

        await model.appear()
        await waitForRegistry(model, revision: 1)

        await owner.emit(try fixture.observation(revision: 3))
        await waitForRegistry(model, revision: 3)

        let staleMessage = expectation(description: "stale registry revision is reported")
        let observation = model.$registryMessage.sink { message in
            if message?.contains("Ignored a stale registry observation") == true {
                staleMessage.fulfill()
            }
        }
        await owner.emit(try fixture.observation(revision: 2))
        await fulfillment(of: [staleMessage], timeout: 3)
        withExtendedLifetime(observation) {}

        XCTAssertEqual(model.registryObservation?.savedID.revision.rawValue, 3)
    }

    func testBlockedLocalCapabilityRemainsVisibleWithoutTransitionAuthority() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let observation = try fixture.observation(revision: 1)
        let capability = LocalAnisetteCapability(
            implementation: .verified,
            technicalQualification: .missing,
            rights: .denied,
            executionGates: .unknown,
            ownerAuthorization: .unknown
        )
        let status = ProviderRuntimeStatus(
            scope: fixture.providerScope,
            revision: ProviderStateRevision(rawValue: 1),
            generations: fixture.generations,
            selection: .remote(
                rowID: fixture.savedRow.id,
                providerID: fixture.savedRow.bridgedProviderID
            ),
            availability: .unavailable,
            localCapability: capability,
            endpointDigest: fixture.savedRow.endpoint.digest,
            registryID: observation.savedID,
            requiresDrain: true
        )
        let owner = FakeProviderPreparation(initialObservation: observation, status: status)
        let model = try fixture.model(preparation: owner)

        await model.appear()
        await waitForRegistry(model, revision: 1)
        model.selectProvider(fixture.savedRow)
        await waitForRuntimeStatus(model)

        XCTAssertEqual(model.runtimeStatus?.availability, .unavailable)
        XCTAssertEqual(model.runtimeStatus?.localCapability, capability)
        model.previewProviderChange()
        model.submitProviderChange()
        let previewCount = await owner.previewCount()
        let submitCount = await owner.submitCount()
        XCTAssertEqual(previewCount, 0)
        XCTAssertEqual(submitCount, 0)
    }

    func testEmptySavedRegistryIsDistinctFromOfflineRefresh() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let observation = ProviderRegistryObservation(
            savedID: try fixture.registryID(revision: 1),
            savedRows: try ProviderRegistrySnapshot(entries: []),
            refresh: .offline,
            lastGood: nil
        )
        let owner = FakeProviderPreparation(initialObservation: observation)
        let model = try fixture.model(preparation: owner)

        await model.appear()
        await waitForRegistry(model, revision: 1)

        XCTAssertTrue(model.savedRows.isEmpty)
        XCTAssertFalse(model.registryUnavailable)
        XCTAssertTrue(model.serverListRefreshDescription.contains("offline"))
    }

    func testTerminatedRegistryObservationIsVisibleAndCanReconnect() async throws {
        let fixture = try ProviderSettingsPresentationFixture()
        let owner = FakeProviderPreparation(initialObservation: try fixture.observation(revision: 1))
        let model = try fixture.model(preparation: owner)

        await model.appear()
        await waitForRegistry(model, revision: 1)
        await owner.finishRegistryObservation()
        await waitForRegistryUnavailable(model, expected: true)
        XCTAssertTrue(model.registryMessage?.contains("observation ended") == true)

        await model.appear()
        await waitForRegistry(model, revision: 1)
        await waitForRegistryUnavailable(model, expected: false)
        let observationCount = await owner.observationCount()
        XCTAssertEqual(observationCount, 2)
        XCTAssertEqual(model.registryObservation?.savedID.revision.rawValue, 1)
    }

    func testInteractiveAndRawEditorsShareOneUncommittedCandidate() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let originalSnapshotID = try XCTUnwrap(model.editorState?.baseSnapshotID)

        let interactiveBinding = ProviderSettingsView.interactiveValueBinding(
            actions: model.editorActions(for: try XCTUnwrap(model.editorState)),
            settingID: "SET-012"
        )
        interactiveBinding.wrappedValue = "interactive-client"
        interactiveBinding.wrappedValue = "interactive-client-final"
        let apply = model.editorActions(for: try XCTUnwrap(model.editorState)).applyInteractiveEdits
        apply()
        await waitForCandidate(model, settingID: "SET-012", value: "interactive-client-final")

        let mode = ProviderSettingsView.editorModeBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
        mode.wrappedValue = .rawJSON
        await waitForEditorMode(model, .rawJSON)
        XCTAssertTrue(model.rawJSONBuffer.contains("interactive-client-final"))
        let rawCandidate = model.rawJSONBuffer.replacingOccurrences(
            of: "interactive-client-final", with: "raw-client"
        )
        let rawBinding = ProviderSettingsView.rawJSONBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
        rawBinding.wrappedValue = rawCandidate
        model.editorActions(for: try XCTUnwrap(model.editorState)).decodeRawJSON()
        await waitForCandidate(model, settingID: "SET-012", value: "raw-client")

        ProviderSettingsView.editorModeBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
            .wrappedValue = .interactive
        await waitForEditorMode(model, .interactive)
        XCTAssertEqual(model.editorFields.first(where: { $0.settingID == "SET-012" })?.value, "raw-client")
        XCTAssertEqual(model.editorState?.baseSnapshotID, originalSnapshotID)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testCurrentModeAndResetCallbacksRemainBoundToTheLiveCandidate() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)

        ProviderSettingsView.editorModeBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
            .wrappedValue = .rawJSON
        await waitForEditorMode(model, .rawJSON)
        ProviderSettingsView.editorModeBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
            .wrappedValue = .interactive
        await waitForEditorMode(model, .interactive)

        ProviderSettingsView.interactiveValueBinding(
            actions: model.editorActions(for: try XCTUnwrap(model.editorState)), settingID: "SET-012"
        ).wrappedValue = "reset-me"
        model.editorActions(for: try XCTUnwrap(model.editorState)).resetInteractiveValue("SET-012")

        XCTAssertTrue(model.pendingResetFields.contains("SET-012"))
        XCTAssertNil(model.pendingInteractiveValues["SET-012"])
        XCTAssertTrue(model.hasUnvalidatedEditorInput)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testCurrentImportActionReplacesOnlyTheTransientCandidate() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let initialSnapshotID = try XCTUnwrap(model.editorState?.baseSnapshotID)

        model.stageInteractiveValue("before-import", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "before-import")
        ProviderSettingsView.editorModeBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
            .wrappedValue = .rawJSON
        await waitForEditorMode(model, .rawJSON)
        let text = model.rawJSONBuffer.replacingOccurrences(of: "before-import", with: "after-import")
        ProviderSettingsView.rawJSONBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
            .wrappedValue = text
        model.editorActions(for: try XCTUnwrap(model.editorState)).importRawJSON()
        await waitForCandidate(model, settingID: "SET-012", value: "after-import")

        XCTAssertFalse(model.rawJSONNeedsValidation)
        XCTAssertEqual(model.editorState?.baseSnapshotID, initialSnapshotID)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testInvalidRawInputPreservesLastValidCandidateAndRevision() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: editor.presentation.savedRow)
        model.stageInteractiveValue("last-good-client", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "last-good-client")
        model.setEditorMode(.rawJSON)
        await waitForEditorMode(model, .rawJSON)
        let before = try XCTUnwrap(model.editorState)

        model.editRawJSON("{ invalid json")
        model.decodeRawJSON()
        await waitForMessage(model, containing: "failed validation")

        XCTAssertEqual(model.editorState?.candidate, before.candidate)
        XCTAssertEqual(model.editorState?.baseSnapshotID, before.baseSnapshotID)
        XCTAssertEqual(model.rawJSONBuffer, "{ invalid json")
        XCTAssertTrue(model.rawJSONNeedsValidation)
        let commits = await editor.repository.commitAttempts()
        let stored = try await editor.repository.snapshot(editor.scope)
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(stored, editor.initialSnapshot)
    }

    func testFailedRawImportPreservesLastValidCandidateAndRevision() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: editor.presentation.savedRow)
        model.stageInteractiveValue("last-good-import-client", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "last-good-import-client")
        model.setEditorMode(.rawJSON)
        await waitForEditorMode(model, .rawJSON)
        let before = try XCTUnwrap(model.editorState)

        model.editRawJSON("{ invalid import")
        model.importRawJSON()
        await waitForMessage(model, containing: "failed validation")

        XCTAssertEqual(model.editorState?.candidate, before.candidate)
        XCTAssertEqual(model.editorState?.baseSnapshotID, before.baseSnapshotID)
        XCTAssertEqual(model.rawJSONBuffer, "{ invalid import")
        XCTAssertTrue(model.rawJSONNeedsValidation)
        let commits = await editor.repository.commitAttempts()
        let stored = try await editor.repository.snapshot(editor.scope)
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(stored, editor.initialSnapshot)
    }

    func testNewerConfigurationObservationPreservesCandidateAndBlocksSubmission() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: editor.presentation.savedRow)
        model.stageInteractiveValue("candidate-client", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "candidate-client")
        let before = try XCTUnwrap(model.editorState)

        try await editor.repository.advanceRevision()
        await waitForEditorStale(model)

        XCTAssertEqual(model.editorState?.candidate, before.candidate)
        XCTAssertTrue(model.editorStale)
        XCTAssertFalse(model.canSaveEditor)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testEligibleRemoteTransitionSubmitsOnlyThroughForegroundOwnerWorkflow() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let observation = try fixture.observation(revision: 1)
        let selection = AnisetteSelection.remote(
            rowID: fixture.savedRow.id,
            providerID: fixture.savedRow.bridgedProviderID
        )
        let status = ProviderRuntimeStatus(
            scope: fixture.providerScope,
            revision: ProviderStateRevision(rawValue: 1),
            generations: fixture.generations,
            selection: selection,
            availability: .available,
            localCapability: LocalAnisetteCapability(
                implementation: .unknown,
                technicalQualification: .unknown,
                rights: .unknown,
                executionGates: .unknown,
                ownerAuthorization: .unknown
            ),
            endpointDigest: fixture.savedRow.endpoint.digest,
            registryID: observation.savedID,
            requiresDrain: true
        )
        let owner = FakeProviderPreparation(
            initialObservation: observation,
            status: status,
            disclosureRow: fixture.savedRow
        )
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: fixture.savedRow)
        model.previewProviderChange()
        await waitForTransitionPreview(model)

        XCTAssertTrue(try XCTUnwrap(model.transitionPreview).status.requiresDrain)
        XCTAssertTrue(model.canSubmitProviderTransition)
        model.submitProviderChange()
        await waitForTransitionState(model)

        let submissions = await owner.submitCount()
        let interaction = await owner.submittedInteraction()
        let previews = await owner.previewCount()
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(interaction, .foreground)
        XCTAssertEqual(previews, 1)
    }

    func testNewRegistryRevisionInvalidatesExistingTransitionPreview() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let observation = try fixture.observation(revision: 1)
        let selection = AnisetteSelection.remote(
            rowID: fixture.savedRow.id,
            providerID: fixture.savedRow.bridgedProviderID
        )
        let status = fixture.runtimeStatus(
            observation: observation, selection: selection, requiresDrain: true
        )
        let owner = FakeProviderPreparation(
            initialObservation: observation, status: status, disclosureRow: fixture.savedRow
        )
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: fixture.savedRow)
        model.previewProviderChange()
        await waitForTransitionPreview(model)
        XCTAssertTrue(model.canSubmitProviderTransition)

        await owner.emit(try fixture.observation(revision: 2))
        await waitForRegistry(model, revision: 2)
        XCTAssertNil(model.transitionPreview)
        XCTAssertFalse(model.canSubmitProviderTransition)
        model.submitProviderChange()
        let submissions = await owner.submitCount()
        XCTAssertEqual(submissions, 0)
    }

    func testNoDrainTransitionIsPresentedAsOwnerReportedAndRemainsOwnerSubmitted() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let observation = try fixture.observation(revision: 1)
        let selection = AnisetteSelection.remote(
            rowID: fixture.savedRow.id,
            providerID: fixture.savedRow.bridgedProviderID
        )
        let status = fixture.runtimeStatus(
            observation: observation, selection: selection, requiresDrain: false
        )
        let owner = FakeProviderPreparation(
            initialObservation: observation, status: status, disclosureRow: fixture.savedRow
        )
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        await openEditor(model, provider: fixture.savedRow)
        model.previewProviderChange()
        await waitForTransitionPreview(model)

        XCTAssertFalse(try XCTUnwrap(model.transitionPreview).status.requiresDrain)
        XCTAssertTrue(model.transitionMessage?.contains("does not require a drain") == true)
        XCTAssertTrue(model.canSubmitProviderTransition)
        model.submitProviderChange()
        await waitForTransitionState(model)
        let submissions = await owner.submitCount()
        let interaction = await owner.submittedInteraction()
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(interaction, .foreground)
    }

    func testStaleEditorDiscardAndReloadActionUsesProductionCallback() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)

        let initialActions = model.editorActions(for: try XCTUnwrap(model.editorState))
        initialActions.setInteractiveValue("staged-before-stale", "SET-012")
        XCTAssertTrue(model.hasUnvalidatedEditorInput)

        try await editor.repository.advanceRevision()
        await waitForEditorStale(model)
        XCTAssertEqual(model.editorState?.baseSnapshotID.revision.rawValue, 1)

        // This is the exact action factory consumed by ProviderSettingsView's Discard and reload button.
        let reload = model.editorActions(for: try XCTUnwrap(model.editorState)).reload
        let reloaded = expectation(description: "the production reload action opens the latest M02 revision")
        var fulfilled = false
        let observation = model.$editorState.sink { state in
            if !fulfilled, state?.baseSnapshotID.revision.rawValue == 2 {
                fulfilled = true
                reloaded.fulfill()
            }
        }
        reload()
        await fulfillment(of: [reloaded], timeout: 3)
        withExtendedLifetime(observation) {}

        XCTAssertFalse(model.editorStale)
        XCTAssertFalse(model.hasUnvalidatedEditorInput)
        XCTAssertEqual(model.editorFields.first(where: { $0.settingID == "SET-012" })?.value, "existing-client")

        // A retained action from the old presentation must not reload over the replacement editor.
        let currentSnapshotID = try XCTUnwrap(model.editorState?.baseSnapshotID)
        reload()
        XCTAssertEqual(model.editorState?.baseSnapshotID, currentSnapshotID)
        XCTAssertFalse(model.editorBusy)

        let authoritative = try await editor.repository.snapshot(editor.scope)
        XCTAssertEqual(authoritative.revision.rawValue, 2)
        XCTAssertEqual(
            authoritative.settings.first(where: { $0.identity.id.rawValue == "SET-012" })?.value.stringValue,
            "existing-client"
        )
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0, "Discard and reload must never commit the stale candidate")
    }

    func testLateReloadSnapshotCannotReplaceNewerSameProviderLoad() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)

        try await editor.repository.advanceRevision()
        await waitForEditorStale(model)
        let delayedRead = await editor.repository.snapshotRequestCount() + 1
        await editor.repository.delaySnapshotRequests([delayedRead])

        model.editorActions(for: try XCTUnwrap(model.editorState)).reload()
        await editor.repository.waitForSnapshotRequest(delayedRead)

        // The first reload has captured revision 2 but has not returned it to the editor.
        try await editor.repository.advanceRevision()
        let newestEditor = expectation(description: "the replacement load opens revision 3")
        let observation = model.$editorState.sink { state in
            if state?.baseSnapshotID.revision.rawValue == 3, state?.isClosed == false {
                newestEditor.fulfill()
            }
        }
        model.reloadEditor(discardCandidate: true)
        await fulfillment(of: [newestEditor], timeout: 3)
        withExtendedLifetime(observation) {}

        await editor.repository.releaseSnapshotRequest(delayedRead)
        // Yield until the released repository continuation has had a chance to reach its
        // selection-identity fence; no wall-clock delay is used.
        for _ in 0..<8 { await Task.yield() }

        XCTAssertEqual(model.editorState?.baseSnapshotID.revision.rawValue, 3)
        XCTAssertFalse(model.editorStale)
        XCTAssertFalse(model.editorBusy)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testRecoveryRequiredEditorCannotDiscardCandidateThroughReloadAction() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let decisions = ApprovingConfigurationDecisionPort()
        let model = try editor.presentation.model(
            preparation: owner, configuration: editor.service, decisions: decisions
        )
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        model.stageInteractiveValue("must-remain-for-reconciliation", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "must-remain-for-reconciliation")
        await waitForEditorCanSave(model)
        await editor.repository.failNextCommitWithUnknownOutcome()

        let recoveryRequired = expectation(description: "unknown commit outcome retains a recovery fence")
        let recoveryObservation = model.$editorRecoveryRequired.sink { required in
            if required { recoveryRequired.fulfill() }
        }
        model.editorActions(for: try XCTUnwrap(model.editorState)).save()
        await fulfillment(of: [recoveryRequired], timeout: 3)
        withExtendedLifetime(recoveryObservation) {}

        let retainedState = try XCTUnwrap(model.editorState)
        XCTAssertTrue(retainedState.isClosed)
        XCTAssertTrue(model.editorStale)
        XCTAssertTrue(model.editorRecoveryRequired)
        let durable = try await editor.repository.snapshot(editor.scope)
        XCTAssertEqual(durable.revision.rawValue, 2)
        XCTAssertEqual(
            durable.settings.first(where: { $0.identity.id.rawValue == "SET-012" })?.value.stringValue,
            "must-remain-for-reconciliation"
        )
        let readsBeforeReload = await editor.repository.snapshotRequestCount()
        let commitsBeforeReload = await editor.repository.commitAttempts()

        model.editorActions(for: retainedState).reload()

        XCTAssertTrue(model.editorRecoveryRequired)
        XCTAssertEqual(model.editorState?.candidate, retainedState.candidate)
        XCTAssertEqual(model.editorFields.first(where: { $0.settingID == "SET-012" })?.value,
                       "must-remain-for-reconciliation")
        let readsAfterReload = await editor.repository.snapshotRequestCount()
        let commitsAfterReload = await editor.repository.commitAttempts()
        XCTAssertEqual(readsAfterReload, readsBeforeReload, "Recovery must block reload admission")
        XCTAssertEqual(commitsAfterReload, commitsBeforeReload, "Reload must not replay a save")
    }

    func testClosedSavedEditorCanReloadThroughVisibleAction() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let decisions = ApprovingConfigurationDecisionPort()
        let model = try editor.presentation.model(
            preparation: owner, configuration: editor.service, decisions: decisions
        )
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        model.stageInteractiveValue("saved-client", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "saved-client")
        await waitForEditorCanSave(model)

        let saved = expectation(description: "saved editor closes and presents the reload action")
        var sawBusy = false
        let saveObservation = model.$editorBusy.sink { busy in
            if busy {
                sawBusy = true
            } else if sawBusy, model.editorState?.isClosed == true {
                saved.fulfill()
            }
        }
        model.editorActions(for: try XCTUnwrap(model.editorState)).save()
        await fulfillment(of: [saved], timeout: 3)
        withExtendedLifetime(saveObservation) {}
        XCTAssertTrue(model.editorStale)
        XCTAssertTrue(model.editorState?.isClosed == true)
        XCTAssertEqual(model.editorCurrentRevision?.rawValue, 2)

        // The button is visible after a successful save; its callback must reopen this exact scoped editor.
        let reload = model.editorActions(for: try XCTUnwrap(model.editorState)).reload
        let reopened = expectation(description: "the closed saved editor is replaced by a live revision-bound editor")
        var fulfilled = false
        let reloadObservation = model.$editorState.sink { state in
            if !fulfilled, state?.baseSnapshotID.revision.rawValue == 2, state?.isClosed == false {
                fulfilled = true
                reopened.fulfill()
            }
        }
        reload()
        await fulfillment(of: [reopened], timeout: 3)
        withExtendedLifetime(reloadObservation) {}

        XCTAssertFalse(model.editorStale)
        XCTAssertFalse(model.editorRecoveryRequired)
        XCTAssertEqual(model.editorFields.first(where: { $0.settingID == "SET-012" })?.value, "saved-client")
        let authoritative = try await editor.repository.snapshot(editor.scope)
        XCTAssertEqual(authoritative.revision.rawValue, 2)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 1, "Reload must not create another M02 commit")
    }

    func testValidConfigurationCandidateCommitsThroughM02AndPublishesSavedRevision() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let decisions = ApprovingConfigurationDecisionPort()
        let model = try editor.presentation.model(
            preparation: owner, configuration: editor.service, decisions: decisions
        )
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        model.stageInteractiveValue("committed-client", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "committed-client")
        await waitForEditorCanSave(model)

        let completed = expectation(description: "M02 save operation reaches its completion boundary")
        var observedBusyState = false
        let operationObservation = model.$editorBusy.sink { busy in
            if busy {
                observedBusyState = true
            } else if observedBusyState {
                completed.fulfill()
            }
        }
        model.editorActions(for: try XCTUnwrap(model.editorState)).save()
        await fulfillment(of: [completed], timeout: 3)
        withExtendedLifetime(operationObservation) {}

        let saved = try await editor.repository.snapshot(editor.scope)
        let commits = await editor.repository.commitAttempts()
        let decisionCount = await decisions.requestCount()
        XCTAssertEqual(saved.revision.rawValue, 2)
        XCTAssertEqual(
            saved.settings.first(where: { $0.identity.id.rawValue == "SET-012" })?.value.stringValue,
            "committed-client"
        )
        XCTAssertEqual(commits, 1)
        XCTAssertFalse(model.editorRecoveryRequired)
        XCTAssertTrue(
            model.editorMessage?.contains("Saved revision") == true,
            "Observed editor save result: \(model.editorMessage ?? "<none>")"
        )
        XCTAssertEqual(decisionCount, 1)

        let committedMessage = try XCTUnwrap(model.editorMessage)
        let observedCommittedRevision = expectation(description: "delayed observation repeats the committed revision")
        let revisionObservation = model.$editorCurrentRevision
            .dropFirst()
            .sink { revision in
                if revision == saved.revision { observedCommittedRevision.fulfill() }
            }
        await editor.repository.replayCurrentSnapshot()
        await fulfillment(of: [observedCommittedRevision], timeout: 3)
        XCTAssertEqual(model.editorMessage, committedMessage)
        withExtendedLifetime(revisionObservation) {}
    }

#if os(iOS)
    func testRetainedRawBindingCannotEditAfterExternalRevisionAdvance() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let initialState = try XCTUnwrap(model.editorState)
        let mode = ProviderSettingsView.editorModeBinding(actions: model.editorActions(for: initialState))
        mode.wrappedValue = .rawJSON
        await waitForEditorMode(model, .rawJSON)

        let state = try XCTUnwrap(model.editorState)
        let binding = ProviderSettingsView.rawJSONBinding(actions: model.editorActions(for: state))
        let originalText = model.rawJSONBuffer
        let originalCandidate = state.candidate
        try await editor.repository.advanceRevision()
        await waitForEditorStale(model)

        binding.wrappedValue = #"{"staleRevision":true}"#

        XCTAssertTrue(model.editorStale)
        XCTAssertEqual(model.rawJSONBuffer, originalText)
        XCTAssertFalse(model.rawJSONNeedsValidation)
        XCTAssertEqual(model.editorState?.candidate, originalCandidate)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testRetainedModeBindingCannotChangeSameProviderReload() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let oldState = try XCTUnwrap(model.editorState)
        let actions = model.editorActions(for: oldState)
        let retainedModeBinding = ProviderSettingsView.editorModeBinding(actions: actions)

        await reloadSameProviderEditor(model)
        retainedModeBinding.wrappedValue = .rawJSON

        XCTAssertFalse(model.editorBusy)
        XCTAssertEqual(model.editorState?.viewMode, .interactive)
    }

    func testRetainedInteractiveBindingCannotStageIntoSameProviderReload() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let field = try XCTUnwrap(model.editorFields.first { $0.settingID == "SET-012" })
        let state = try XCTUnwrap(model.editorState)
        let actions = model.editorActions(for: state)
        let retainedBinding = ProviderSettingsView.interactiveValueBinding(
            actions: actions, settingID: field.settingID
        )

        await reloadSameProviderEditor(model)
        retainedBinding.wrappedValue = "stale-callback-value"

        XCTAssertNil(model.pendingInteractiveValues[field.settingID])
        XCTAssertFalse(model.hasUnvalidatedEditorInput)
    }

    func testCapturedInteractiveBindingAllowsSequentialEditsToSameCandidate() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let state = try XCTUnwrap(model.editorState)
        let actions = model.editorActions(for: state)
        let binding = ProviderSettingsView.interactiveValueBinding(actions: actions, settingID: "SET-012")

        binding.wrappedValue = "first-keystroke"
        binding.wrappedValue = "complete-value"

        XCTAssertEqual(model.pendingInteractiveValues["SET-012"], "complete-value")
        XCTAssertTrue(model.hasUnvalidatedEditorInput)
        XCTAssertEqual(model.editorState?.candidate, state.candidate)
    }

    func testRetainedResetCannotResetSameProviderReload() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let state = try XCTUnwrap(model.editorState)
        let reset = model.editorActions(for: state).resetInteractiveValue

        await reloadSameProviderEditor(model)
        reset("SET-012")

        XCTAssertFalse(model.pendingResetFields.contains("SET-012"))
        XCTAssertFalse(model.hasUnvalidatedEditorInput)
    }

    func testRetainedRawBindingCannotEditSameProviderReload() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        model.setEditorMode(.rawJSON)
        await waitForEditorMode(model, .rawJSON)
        let state = try XCTUnwrap(model.editorState)
        let actions = model.editorActions(for: state)
        let retainedBinding = ProviderSettingsView.rawJSONBinding(actions: actions)

        await reloadSameProviderEditor(model)
        model.setEditorMode(.rawJSON)
        await waitForEditorMode(model, .rawJSON)
        let replacementText = model.rawJSONBuffer
        retainedBinding.wrappedValue = #"{"stale":true}"#

        XCTAssertEqual(model.rawJSONBuffer, replacementText)
        XCTAssertFalse(model.rawJSONNeedsValidation)
    }

    func testRetainedImportCannotReplaceCandidateAfterSameProviderReload() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        ProviderSettingsView.editorModeBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
            .wrappedValue = .rawJSON
        await waitForEditorMode(model, .rawJSON)
        let text = model.rawJSONBuffer.replacingOccurrences(of: "existing-client", with: "stale-import")
        ProviderSettingsView.rawJSONBinding(actions: model.editorActions(for: try XCTUnwrap(model.editorState)))
            .wrappedValue = text
        let retainedImport = model.editorActions(for: try XCTUnwrap(model.editorState)).importRawJSON

        await reloadSameProviderEditor(model)
        let replacementCandidate = try XCTUnwrap(model.editorState?.candidate)
        retainedImport()
        await Task.yield()

        XCTAssertFalse(model.editorBusy)
        XCTAssertEqual(model.editorState?.candidate, replacementCandidate)
        XCTAssertFalse(model.rawJSONNeedsValidation)
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testRetainedEditorBindingCannotOperateAfterPresentationReopens() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let model = try editor.presentation.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        let staleBinding = ProviderSettingsView.interactiveValueBinding(
            actions: model.editorActions(for: try XCTUnwrap(model.editorState)), settingID: "SET-012"
        )

        model.disappear()
        await openEditor(model, provider: editor.presentation.savedRow)
        let replacementCandidate = try XCTUnwrap(model.editorState?.candidate)
        staleBinding.wrappedValue = "after-dismissal"

        XCTAssertEqual(model.editorState?.candidate, replacementCandidate)
        XCTAssertNil(model.pendingInteractiveValues["SET-012"])
        let commits = await editor.repository.commitAttempts()
        XCTAssertEqual(commits, 0)
    }

    func testRetainedSaveCannotSubmitReplacementCandidate() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let owner = FakeProviderPreparation(initialObservation: try editor.presentation.observation(revision: 1))
        let decisions = ApprovingConfigurationDecisionPort()
        let model = try editor.presentation.model(
            preparation: owner, configuration: editor.service, decisions: decisions
        )
        defer { model.disappear() }
        await openEditor(model, provider: editor.presentation.savedRow)
        model.stageInteractiveValue("first-candidate", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "first-candidate")
        await waitForEditorCanSave(model)
        let firstState = try XCTUnwrap(model.editorState)
        let retainedSave = model.editorActions(for: firstState).save

        await reloadSameProviderEditor(model)
        model.stageInteractiveValue("replacement-candidate", settingID: "SET-012")
        model.applyInteractiveEdits()
        await waitForCandidate(model, settingID: "SET-012", value: "replacement-candidate")
        await waitForEditorCanSave(model)
        let replacementCandidate = try XCTUnwrap(model.editorState?.candidate)

        retainedSave()
        await Task.yield()

        XCTAssertFalse(model.editorBusy)
        XCTAssertEqual(model.editorState?.candidate, replacementCandidate)
        XCTAssertTrue(model.canSaveEditor)
        let commitCount = await editor.repository.commitAttempts()
        let decisionCount = await decisions.requestCount()
        XCTAssertEqual(commitCount, 0)
        XCTAssertEqual(decisionCount, 0)
    }

    func testRetainedDialogDismissalCannotCancelAtoBtoAReplacementRequest() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let second = try fixture.row(id: UUID(), name: "Second", endpoint: "https://second.example/acquire")
        let third = try fixture.row(id: UUID(), name: "Third", endpoint: "https://third.example/acquire")
        let initial = ProviderRegistryObservation(
            savedID: try fixture.registryID(revision: 1),
            savedRows: try ProviderRegistrySnapshot(entries: [fixture.savedRow, second, third]),
            refresh: .offline,
            lastGood: nil
        )
        let owner = FakeProviderPreparation(initialObservation: initial)
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: fixture.savedRow)
        model.stageInteractiveValue("unsaved", settingID: "SET-012")
        model.selectProvider(second)
        XCTAssertEqual(model.pendingDiscardRowID, second.id)
        let retainedDismissal = ProviderSettingsView.providerSwitchDismissalBinding(
            model: model, action: model.providerSwitchDismissalAction()
        )

        model.selectProvider(third)
        XCTAssertEqual(model.pendingDiscardRowID, third.id)
        model.selectProvider(second)
        XCTAssertEqual(model.pendingDiscardRowID, second.id)
        retainedDismissal.wrappedValue = false

        XCTAssertEqual(model.pendingDiscardRowID, second.id)
        XCTAssertEqual(model.selectedRowID, fixture.savedRow.id)
        XCTAssertTrue(model.hasUnvalidatedEditorInput)
    }

    func testRetainedDiscardConfirmationCannotResolveAReplacementRequest() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let second = try fixture.row(id: UUID(), name: "Second", endpoint: "https://second.example/acquire")
        let third = try fixture.row(id: UUID(), name: "Third", endpoint: "https://third.example/acquire")
        let initial = ProviderRegistryObservation(
            savedID: try fixture.registryID(revision: 1),
            savedRows: try ProviderRegistrySnapshot(entries: [fixture.savedRow, second, third]),
            refresh: .offline,
            lastGood: nil
        )
        let owner = FakeProviderPreparation(initialObservation: initial)
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: fixture.savedRow)
        model.stageInteractiveValue("unsaved", settingID: "SET-012")
        model.selectProvider(second)
        let retainedDiscard = model.providerSwitchDecisionAction(discard: true)

        model.selectProvider(third)
        model.selectProvider(second)
        retainedDiscard()

        XCTAssertEqual(model.pendingDiscardRowID, second.id)
        XCTAssertEqual(model.selectedRowID, fixture.savedRow.id)
        XCTAssertTrue(model.hasUnvalidatedEditorInput)
    }

    func testCurrentDialogDismissalCancelsOnlyItsPendingRequest() async throws {
        let editor = try ProviderSettingsEditorFixture()
        let fixture = editor.presentation
        let second = try fixture.row(id: UUID(), name: "Second", endpoint: "https://second.example/acquire")
        let initial = ProviderRegistryObservation(
            savedID: try fixture.registryID(revision: 1),
            savedRows: try ProviderRegistrySnapshot(entries: [fixture.savedRow, second]),
            refresh: .offline,
            lastGood: nil
        )
        let owner = FakeProviderPreparation(initialObservation: initial)
        let model = try fixture.model(preparation: owner, configuration: editor.service)
        defer { model.disappear() }
        await openEditor(model, provider: fixture.savedRow)
        model.stageInteractiveValue("unsaved", settingID: "SET-012")
        model.selectProvider(second)
        let dismissal = ProviderSettingsView.providerSwitchDismissalBinding(
            model: model, action: model.providerSwitchDismissalAction()
        )

        dismissal.wrappedValue = false

        XCTAssertNil(model.pendingDiscardRowID)
        XCTAssertEqual(model.selectedRowID, fixture.savedRow.id)
        XCTAssertTrue(model.hasUnvalidatedEditorInput)
    }
#endif

#if os(iOS)
    func testRenderedProviderEditorControlsHaveAccessibleNames() async throws {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("A foreground application scene is required for hosted accessibility inspection")
        }

        let fixture = try ProviderSettingsPresentationFixture()
        let owner = FakeProviderPreparation(initialObservation: try fixture.observation(revision: 1))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(
            rootView: ProviderSettingsView(dependencies: try fixture.dependencies(preparation: owner))
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        host.view.layoutIfNeeded()
        await Task.yield()
        let renderedViews = providerSettingsUIKitDescendants(of: host.view)
        let fields = renderedViews.compactMap { $0 as? UITextField }
        let accessibleNames = Set(fields.compactMap { $0.accessibilityLabel ?? $0.placeholder })
        XCTAssertGreaterThanOrEqual(fields.count, 2, "Expected the provider name and endpoint controls to render")
        XCTAssertTrue(accessibleNames.contains("Provider name"), "Rendered provider-name control must have a name")
        XCTAssertTrue(accessibleNames.contains("HTTPS or WSS endpoint"), "Rendered provider-endpoint control must have a name")
    }
#endif

    private func waitForRegistry(
        _ model: ProviderSettingsPresentationModel,
        revision: UInt64
    ) async {
        let received = expectation(description: "registry revision \(revision) is observed")
        var fulfilled = false
        let observation = model.$registryObservation.sink { value in
            if !fulfilled, value?.savedID.revision.rawValue == revision {
                fulfilled = true
                received.fulfill()
            }
        }
        await fulfillment(of: [received], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForRegistryUnavailable(
        _ model: ProviderSettingsPresentationModel,
        expected value: Bool
    ) async {
        let changed = expectation(description: "registry unavailable becomes \(value)")
        var fulfilled = false
        let observation = model.$registryUnavailable.sink { unavailable in
            if !fulfilled, unavailable == value {
                fulfilled = true
                changed.fulfill()
            }
        }
        await fulfillment(of: [changed], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForRuntimeStatus(_ model: ProviderSettingsPresentationModel) async {
        let received = expectation(description: "owner runtime status is observed")
        let observation = model.$runtimeStatus.sink { value in
            if value != nil { received.fulfill() }
        }
        await fulfillment(of: [received], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func reloadSameProviderEditor(_ model: ProviderSettingsPresentationModel) async {
        let cleared = expectation(description: "same-provider reload clears the prior editor")
        let loaded = expectation(description: "same-provider reload opens a replacement editor")
        var sawCleared = false
        var sawReplacement = false
        let observation = model.$editorState.sink { state in
            if !sawCleared, state == nil {
                sawCleared = true
                cleared.fulfill()
            } else if sawCleared, !sawReplacement, state != nil {
                sawReplacement = true
                loaded.fulfill()
            }
        }
        model.reloadEditor(discardCandidate: true)
        await fulfillment(of: [cleared, loaded], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func openEditor(
        _ model: ProviderSettingsPresentationModel,
        provider: ProviderRegistryEntry
    ) async {
        await model.appear()
        await waitForRegistry(model, revision: 1)
        model.selectProvider(provider)
        let loaded = expectation(description: "provider editor is loaded")
        let observation = model.$editorState.sink { state in
            if state != nil { loaded.fulfill() }
        }
        await fulfillment(of: [loaded], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForEditorRevision(
        _ model: ProviderSettingsPresentationModel,
        rawValue: UInt64
    ) async {
        let changed = expectation(description: "current configuration observation receives revision \(rawValue)")
        var fulfilled = false
        let observation = model.$editorCurrentRevision.sink { revision in
            if !fulfilled, revision?.rawValue == rawValue {
                fulfilled = true
                changed.fulfill()
            }
        }
        await fulfillment(of: [changed], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForCandidate(
        _ model: ProviderSettingsPresentationModel,
        settingID: String,
        value: String
    ) async {
        let accepted = expectation(description: "candidate contains the accepted value")
        let observation = model.$editorState.sink { state in
            guard let entry = state?.candidate.entries.first(where: { $0.identifier == settingID }),
                  case let .set(.string(candidateValue)) = entry.action,
                  candidateValue == value else { return }
            accepted.fulfill()
        }
        await fulfillment(of: [accepted], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForEditorMode(_ model: ProviderSettingsPresentationModel, _ mode: ConfigurationEditorViewMode) async {
        let changed = expectation(description: "editor mode changes to \(mode)")
        let observation = model.$editorState.sink { state in
            if state?.viewMode == mode { changed.fulfill() }
        }
        await fulfillment(of: [changed], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForMessage(_ model: ProviderSettingsPresentationModel, containing value: String) async {
        let received = expectation(description: "editor reports the expected failure")
        let observation = model.$editorMessage.sink { message in
            if message?.contains(value) == true { received.fulfill() }
        }
        await fulfillment(of: [received], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForEditorStale(_ model: ProviderSettingsPresentationModel) async {
        let stale = expectation(description: "a newer M02 revision blocks the editor")
        let observation = model.$editorStale.sink { value in
            if value { stale.fulfill() }
        }
        await fulfillment(of: [stale], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForEditorCanSave(_ model: ProviderSettingsPresentationModel) async {
        let ready = expectation(description: "validated editor candidate is ready to save")
        var fulfilled = false
        let observation = model.$editorBusy.sink { busy in
            if !fulfilled, !busy, model.canSaveEditor {
                fulfilled = true
                ready.fulfill()
            }
        }
        await fulfillment(of: [ready], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForTransitionPreview(_ model: ProviderSettingsPresentationModel) async {
        let previewed = expectation(description: "exact M04 transition preview is presented")
        let observation = model.$transitionPreview.sink { value in
            if value != nil { previewed.fulfill() }
        }
        await fulfillment(of: [previewed], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private func waitForTransitionState(_ model: ProviderSettingsPresentationModel) async {
        let received = expectation(description: "owner transition result is presented")
        let observation = model.$transitionState.sink { value in
            if value == .awaitingConsent { received.fulfill() }
        }
        await fulfillment(of: [received], timeout: 3)
        withExtendedLifetime(observation) {}
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0x90, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, byte))
    }
}

@MainActor
private struct ProviderSettingsPresentationFixture {
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = AccountID(rawValue: Self.uuid(2))
    let savedRow: ProviderRegistryEntry
    let providerScope: ProviderScope
    let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))

    init() throws {
        savedRow = try Self.row(id: Self.uuid(3), name: "Saved", endpoint: "https://saved.example/acquire")
        providerScope = ProviderScope(
            installationID: installationID,
            owner: .account(accountID),
            revision: ProviderRevision(
                providerID: savedRow.bridgedProviderID,
                configurationRevision: ProviderConfigurationRevision(rawValue: 1),
                generation: ProviderGeneration(rawValue: 1)
            )
        )
    }

    func model(
        preparation: any AnisettePreparationPort,
        configuration: ConfigurationService? = nil,
        decisions: (any DecisionPort)? = nil
    ) throws -> ProviderSettingsPresentationModel {
        ProviderSettingsPresentationModel(dependencies: try dependencies(
            preparation: preparation,
            configuration: configuration,
            decisions: decisions
        ))
    }

    func dependencies(
        preparation: any AnisettePreparationPort,
        configuration: ConfigurationService? = nil,
        decisions: (any DecisionPort)? = nil
    ) throws -> ProviderSettingsPresentationDependencies {
        let schema = try SettingSchema(descriptors: ProviderSettings.configurationDescriptors())
        let configuration = try configuration ?? ConfigurationService(
            repository: UnavailableConfigurationPort(), schema: schema, ownerPorts: []
        )
        let generations = self.generations
        let operationID = OperationID(rawValue: Self.uuid(7))
        return ProviderSettingsPresentationDependencies(
            configuration: configuration,
            preparation: preparation,
            decisions: decisions ?? UnavailableDecisionPort(),
            providerScope: providerScope,
            contextForSnapshot: { scope, snapshotID in
                try FrozenContext(
                    operationID: operationID,
                    scope: scope.identity,
                    configurationRevision: snapshotID.revision,
                    generations: generations,
                    deadline: OperationDeadline(instant: Date().addingTimeInterval(60)),
                    interactionPolicy: .foreground
                )
            }
        )
    }

    func row(id: UUID, name: String, endpoint: String) throws -> ProviderRegistryEntry {
        try Self.row(id: id, name: name, endpoint: endpoint)
    }

    func registryID(revision: UInt64) throws -> ConfigSnapshotID {
        try ConfigSnapshotID(
            scope: Scope(installationID: installationID),
            schemaVersion: SettingSchema.v1Version,
            revision: ConfigurationRevision(rawValue: revision)
        )
    }

    func observation(revision: UInt64) throws -> ProviderRegistryObservation {
        ProviderRegistryObservation(
            savedID: try registryID(revision: revision),
            savedRows: try ProviderRegistrySnapshot(entries: [savedRow]),
            refresh: .offline,
            lastGood: nil
        )
    }

    func runtimeStatus(
        observation: ProviderRegistryObservation,
        selection: AnisetteSelection,
        requiresDrain: Bool
    ) -> ProviderRuntimeStatus {
        ProviderRuntimeStatus(
            scope: providerScope,
            revision: ProviderStateRevision(rawValue: 1),
            generations: generations,
            selection: selection,
            availability: .available,
            localCapability: LocalAnisetteCapability(
                implementation: .unknown,
                technicalQualification: .unknown,
                rights: .unknown,
                executionGates: .unknown,
                ownerAuthorization: .unknown
            ),
            endpointDigest: savedRow.endpoint.digest,
            registryID: observation.savedID,
            requiresDrain: requiresDrain
        )
    }

    private static func row(id: UUID, name: String, endpoint: String) throws -> ProviderRegistryEntry {
        try ProviderRegistryEntry(
            id: id, name: name, endpoint: ProviderRegistryEndpoint(endpoint)
        )
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0x90, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, byte))
    }
}

@MainActor
private struct ProviderSettingsEditorFixture {
    let presentation: ProviderSettingsPresentationFixture
    let schema: SettingSchema
    let scope: SettingScope
    let initialSnapshot: ConfigSnapshot
    let repository: ProviderSettingsConfigurationRepository
    let service: ConfigurationService

    init() throws {
        presentation = try ProviderSettingsPresentationFixture()
        let protectedScope = try presentation.providerScope.protectedStorageScope()
        scope = try SettingScope(identity: protectedScope, providerID: presentation.savedRow.bridgedProviderID)
        let descriptors = try ProviderSettings.configurationDescriptors().filter {
            (12...20).contains(Int($0.id.rawValue.dropFirst(4)) ?? -1)
        }
        schema = try SettingSchema(descriptors: descriptors)
        let revision = ConfigurationRevision(rawValue: 1)
        let snapshotID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: SettingSchema.v1Version,
            revision: revision
        )
        initialSnapshot = try ConfigSnapshot(
            id: snapshotID,
            scope: scope,
            settings: [ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-012"), scope: scope),
                value: try SettingValue(string: "existing-client"),
                businessOwner: .anisette
            )]
        )
        repository = ProviderSettingsConfigurationRepository(
            initial: initialSnapshot,
            schema: schema,
            generations: presentation.generations
        )
        service = try ConfigurationService(
            repository: repository,
            schema: schema,
            ownerPorts: [.init(owner: .anisette, port: ProviderSettingsConfigurationOwnerFake())]
        )
    }
}

private actor FakeProviderPreparation: AnisettePreparationPort {
    private var currentObservation: ProviderRegistryObservation?
    private let status: ProviderRuntimeStatus?
    private let disclosureRow: ProviderRegistryEntry?
    private var continuations: [Int: AsyncStream<ProviderRegistryObservation>.Continuation] = [:]
    private var streams: [Int: AsyncStream<ProviderRegistryObservation>] = [:]
    private let delayedObservationRequests: Set<Int>
    private var pendingObservationReturns: [Int: CheckedContinuation<AsyncStream<ProviderRegistryObservation>, any Error>] = [:]
    private var observationRequestWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var previews = 0
    private var submissions = 0
    private var lastSubmissionInteraction: InteractionPolicy?
    private var observations = 0

    init(
        initialObservation: ProviderRegistryObservation,
        status: ProviderRuntimeStatus? = nil,
        disclosureRow: ProviderRegistryEntry? = nil,
        delayedObservationRequests: Set<Int> = []
    ) {
        currentObservation = initialObservation
        self.status = status
        self.disclosureRow = disclosureRow
        self.delayedObservationRequests = delayedObservationRequests
    }

    func observeRegistry() async throws -> AsyncStream<ProviderRegistryObservation> {
        observations += 1
        let requestID = observations
        let channel = AsyncStream<ProviderRegistryObservation>.makeStream(bufferingPolicy: .bufferingNewest(16))
        continuations[requestID] = channel.continuation
        streams[requestID] = channel.stream
        if let currentObservation { channel.continuation.yield(currentObservation) }
        let readyRequests = observationRequestWaiters.keys.filter { observations >= $0 }
        for requestedCount in readyRequests {
            let waiters = observationRequestWaiters.removeValue(forKey: requestedCount) ?? []
            waiters.forEach { $0.resume() }
        }
        guard delayedObservationRequests.contains(requestID) else { return channel.stream }
        return try await withCheckedThrowingContinuation { continuation in
            pendingObservationReturns[requestID] = continuation
        }
    }

    func waitForObservationRequest(_ requestID: Int) async {
        guard observations < requestID else { return }
        await withCheckedContinuation { continuation in
            observationRequestWaiters[requestID, default: []].append(continuation)
        }
    }

    func releaseObservationRequest(_ requestID: Int) {
        guard let continuation = pendingObservationReturns.removeValue(forKey: requestID),
              let stream = streams[requestID] else { return }
        continuation.resume(returning: stream)
    }

    func emit(_ observation: ProviderRegistryObservation, toRegistration requestID: Int? = nil) {
        currentObservation = observation
        continuations[requestID ?? observations]?.yield(observation)
    }

    func finishRegistryObservation(registration requestID: Int? = nil) {
        let key = requestID ?? observations
        continuations[key]?.finish()
        continuations.removeValue(forKey: key)
    }

    func observationCount() -> Int { observations }

    func refreshRegistry(
        expected: ConfigSnapshotID,
        deadline: MonotonicDeadline
    ) async throws -> ProviderRegistryObservation {
        throw Self.unavailableFailure()
    }

    func providerStatus(
        for scope: ProviderScope,
        selection: AnisetteSelection
    ) async throws -> ProviderRuntimeStatus? {
        guard let status, status.scope == scope, status.selection == selection else { return nil }
        return status
    }

    func previewTransition(_ intent: ProviderTransitionIntent) async throws -> ProviderTransitionPreview {
        previews += 1
        guard let status, let disclosureRow else { throw Self.unavailableFailure() }
        let disclosure = try RemoteProviderDisclosure(intent: intent, row: disclosureRow, status: status)
        return ProviderTransitionPreview(
            id: Self.uuid(UInt8(80 + previews)), intent: intent, status: status, disclosure: disclosure
        )
    }

    func submitTransition(
        _ preview: ProviderTransitionPreview,
        interaction: InteractionPolicy
    ) async throws -> ProviderTransitionState {
        submissions += 1
        lastSubmissionInteraction = interaction
        return .awaitingConsent
    }

    func transitionState(id: UUID) async -> ProviderTransitionState? { nil }
    func release(_ lease: AnisetteLease) async throws { throw Self.unavailableFailure() }
    func reconcileLeaseRelease(_ leaseID: UUID) async throws { throw Self.unavailableFailure() }
    func reconcileAcquisition(_ request: AnisetteRequest) async throws { throw Self.unavailableFailure() }
    func previewCount() -> Int { previews }
    func submitCount() -> Int { submissions }
    func submittedInteraction() -> InteractionPolicy? { lastSubmissionInteraction }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0x90, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, byte))
    }

    private static func unavailableFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .unavailable,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}

private actor ProviderSettingsConfigurationRepository: ConfigurationPort {
    private var current: ConfigSnapshot
    private let schema: SettingSchema
    private let generations: ContextGenerations
    private let now = Date()
    private var proposedSnapshots: [UUID: ConfigSnapshot] = [:]
    private var previewSequence: UInt8 = 1
    private var commits = 0
    private var nextCommitFailure: Failure?
    private var snapshotReads = 0
    private var delayedSnapshotRequests = Set<Int>()
    private var pendingSnapshotReturns: [
        Int: (CheckedContinuation<ConfigSnapshot, any Error>, ConfigSnapshot)
    ] = [:]
    private var snapshotRequestWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var observerRequestCount = 0
    private var observerContinuations: [Int: AsyncThrowingStream<ConfigSnapshot, Error>.Continuation] = [:]
    private var observationStreams: [Int: AsyncThrowingStream<ConfigSnapshot, Error>] = [:]
    private var delayedObservationRequests: Set<Int> = []
    private var pendingObservationReturns: [
        Int: CheckedContinuation<AsyncThrowingStream<ConfigSnapshot, Error>, any Error>
    ] = [:]
    private var observationRequestWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

    init(initial: ConfigSnapshot, schema: SettingSchema, generations: ContextGenerations) {
        current = initial
        self.schema = schema
        self.generations = generations
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        snapshotReads += 1
        let requestID = snapshotReads
        guard scope == current.scope, schema.validateSnapshot(current).isEmpty else {
            throw Self.failure(.staleGeneration)
        }
        let result = current
        for waiter in snapshotRequestWaiters.removeValue(forKey: requestID) ?? [] {
            waiter.resume()
        }
        guard delayedSnapshotRequests.contains(requestID) else { return result }
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<ConfigSnapshot, any Error>) in
            pendingSnapshotReturns[requestID] = (continuation, result)
        }
    }

    func delaySnapshotRequests(_ requestIDs: [Int]) {
        delayedSnapshotRequests = Set(requestIDs)
    }

    func waitForSnapshotRequest(_ requestID: Int) async {
        guard snapshotReads < requestID else { return }
        await withCheckedContinuation { continuation in
            snapshotRequestWaiters[requestID, default: []].append(continuation)
        }
    }

    func releaseSnapshotRequest(_ requestID: Int) {
        guard let (continuation, result) = pendingSnapshotReturns.removeValue(forKey: requestID) else { return }
        continuation.resume(returning: result)
    }

    func snapshotRequestCount() -> Int { snapshotReads }

    func observeSnapshots(_ scope: SettingScope) async throws -> AsyncThrowingStream<ConfigSnapshot, Error> {
        guard scope == current.scope else { throw Self.failure(.staleGeneration) }
        observerRequestCount += 1
        let requestID = observerRequestCount
        let channel = AsyncThrowingStream<ConfigSnapshot, Error>.makeStream()
        observerContinuations[requestID] = channel.continuation
        observationStreams[requestID] = channel.stream
        channel.continuation.yield(current)
        for waiter in observationRequestWaiters.removeValue(forKey: requestID) ?? [] {
            waiter.resume()
        }
        if delayedObservationRequests.contains(requestID) {
            return try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<AsyncThrowingStream<ConfigSnapshot, Error>, any Error>) in
                pendingObservationReturns[requestID] = continuation
            }
        }
        return channel.stream
    }

    func delayObservationRequests(_ requestIDs: [Int]) {
        delayedObservationRequests = Set(requestIDs)
    }

    func waitForObservationRequest(_ requestID: Int) async {
        guard observerRequestCount < requestID else { return }
        await withCheckedContinuation { continuation in
            observationRequestWaiters[requestID, default: []].append(continuation)
        }
    }

    func releaseObservationRequest(_ requestID: Int) {
        guard let continuation = pendingObservationReturns.removeValue(forKey: requestID),
              let stream = observationStreams[requestID] else { return }
        continuation.resume(returning: stream)
    }

    func finishObservation(_ requestID: Int) {
        observerContinuations[requestID]?.finish()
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
        let result = try schema.validate(
            candidate,
            against: current,
            expectedRevision: expectedRevision,
            currentGenerations: generations,
            at: now
        )
        guard result.isValid, let proposed = result.proposedSnapshot else {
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
        let id = Self.uuid(previewSequence)
        previewSequence &+= 1
        let plan = try ChangePlan(id: id, validation: validation)
        proposedSnapshots[plan.id] = proposed
        return plan
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        guard current.id == plan.baseSnapshotID,
              let proposed = proposedSnapshots[plan.id],
              proposed.id == plan.proposedSnapshotID else {
            throw Self.failure(.staleGeneration)
        }
        try plan.validateForCommit(current: current, currentGenerations: generations, at: now)
        current = proposed
        commits += 1
        observerContinuations.values.forEach { $0.yield(current) }
        if let failure = nextCommitFailure {
            nextCommitFailure = nil
            throw failure
        }
        return current
    }

    func replayCurrentSnapshot() {
        observerContinuations.values.forEach { $0.yield(current) }
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw Self.failure(.unavailable)
    }

    func advanceRevision() throws {
        let nextID = ConfigSnapshotID(
            scope: current.id.scope,
            schemaVersion: current.id.schemaVersion,
            revision: try current.revision.successor()
        )
        current = try ConfigSnapshot(
            id: nextID,
            scope: current.scope,
            settings: current.settings,
            compatibilityEntries: current.compatibilityEntries,
            providerRegistry: current.providerRegistry
        )
        observerContinuations.values.forEach { $0.yield(current) }
    }

    func commitAttempts() -> Int { commits }

    func failNextCommitWithUnknownOutcome() {
        nextCommitFailure = Self.unknownOutcomeFailure()
    }

    private static func unknownOutcomeFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .unknownOutcome,
            phase: .committing,
            retry: .afterReconciliation,
            effectCertainty: .unknown,
            recoveryAction: .reconcileEffect
        ))
    }

    private static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: code,
            phase: .validating,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .repairConfiguration
        ))
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0x90, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, byte))
    }
}

private actor ProviderSettingsConfigurationOwnerFake: ConfigurationOwnerTransitionPort {
    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {}
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {}
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {}

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        try ConfigurationObservation(
            scope: request.scope,
            snapshotID: request.targetSnapshotID,
            sequence: EventSequence(rawValue: 1),
            phase: .active,
            activeRevision: request.targetSnapshotID.revision,
            effectCertainty: .confirmed
        )
    }
}

private actor UnavailableConfigurationPort: ConfigurationPort {
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { throw Self.unavailableFailure() }

    func observeSnapshots(_ scope: SettingScope) async throws -> AsyncThrowingStream<ConfigSnapshot, Error> {
        throw Self.unavailableFailure()
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        throw Self.unavailableFailure()
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw Self.unavailableFailure() }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw Self.unavailableFailure()
    }

    private static func unavailableFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .unavailable,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}

private actor UnavailableDecisionPort: DecisionPort {
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw unavailableFailure()
    }

    func request(_ prompt: ProviderConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        throw unavailableFailure()
    }

    private func unavailableFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .userInteraction,
            code: .unavailable,
            phase: .awaitingDecision,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}

private actor ApprovingConfigurationDecisionPort: DecisionPort {
    private var requests = 0

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        guard interaction == .foreground else {
            throw Failure(classification: FailureClassification(
                domain: .userInteraction,
                code: .unavailable,
                phase: .awaitingDecision,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ), operationID: request.operationID, attemptID: request.attemptID)
        }
        requests += 1
        return DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .approve
        )
    }

    func request(_ prompt: ProviderConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        try await request(prompt.request, interaction: interaction)
    }

    func requestCount() -> Int { requests }
}

#if os(iOS)
@MainActor
private func providerSettingsUIKitDescendants(of view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(providerSettingsUIKitDescendants(of:))
}
#endif
