import Combine
import Dispatch
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import ByStoreDomain
import ByStoreWorkflows

struct ProviderSettingsView: View {
    @StateObject private var model: ProviderSettingsPresentationModel
    @State private var newProviderName = ""
    @State private var newProviderEndpoint = ""
    @State private var registryExportTask: Task<Void, Never>?
    @State private var exportingRegistry = false
    @State private var importingRegistry = false
    @State private var registryDocument: ProviderRegistryDocument?
    @State private var sharingRegistry: ProviderRegistryShare?

    init(dependencies: ProviderSettingsPresentationDependencies) {
        _model = StateObject(wrappedValue: ProviderSettingsPresentationModel(dependencies: dependencies))
    }

    @MainActor
    static func providerSwitchDismissalBinding(
        model: ProviderSettingsPresentationModel,
        action: @escaping @MainActor () -> Void
    ) -> Binding<Bool> {
        Binding(
            get: { model.pendingDiscardRowID != nil },
            set: { if !$0 { action() } }
        )
    }

    @MainActor
    static func editorModeBinding(
        actions: ProviderSettingsEditorActions
    ) -> Binding<ConfigurationEditorViewMode> {
        Binding(get: { actions.viewMode() }, set: { actions.setViewMode($0) })
    }

    @MainActor
    static func interactiveValueBinding(
        actions: ProviderSettingsEditorActions,
        settingID: String
    ) -> Binding<String> {
        Binding(
            get: { actions.interactiveValue(settingID) },
            set: { actions.setInteractiveValue($0, settingID) }
        )
    }

    @MainActor
    static func rawJSONBinding(actions: ProviderSettingsEditorActions) -> Binding<String> {
        Binding(get: { actions.rawJSONText() }, set: { actions.setRawJSONText($0) })
    }

    var body: some View {
        let keepEditingProviderSwitch = model.providerSwitchDecisionAction(discard: false)
        let discardProviderSwitch = model.providerSwitchDecisionAction(discard: true)
        let dismissProviderSwitch = model.providerSwitchDismissalAction()
        let registryActions = model.registryActions()
        return Form {
            Section("Provider registry") {
                Text("The saved server registry is an offline configuration value. It is separate from network availability, owner eligibility, consent, and activation.")
                    .font(.subheadline)
                Text(model.serverListRefreshDescription)
                    .font(.footnote)
                    .accessibilityIdentifier("provider-server-list-refresh-status")
                ForEach(model.registryDraft, id: \.id) { row in
                    registryRow(row)
                }
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Provider name", text: $newProviderName)
                        .textInputAutocapitalization(.words)
                        .accessibilityLabel("New provider name")
                        .disabled(model.registryObservation == nil || model.registryBusy)
                    TextField("HTTPS or WSS endpoint", text: $newProviderEndpoint)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("New provider endpoint")
                        .disabled(model.registryObservation == nil || model.registryBusy)
                    Button("Add to unsaved registry candidate") {
                        if registryActions.add(newProviderName, newProviderEndpoint) {
                            newProviderName = ""
                            newProviderEndpoint = ""
                        }
                    }
                    .disabled(model.registryObservation == nil || newProviderName.isEmpty
                        || newProviderEndpoint.isEmpty || model.registryBusy)
                }
                HStack {
                    Button("Refresh server list", action: registryActions.refresh)
                        .disabled(model.registryBusy || model.registryObservation == nil)
                    Button("Stage retrieved list", action: registryActions.stageRefreshed)
                        .disabled(!model.hasCurrentRefreshedCandidate || model.registryDraftStale || model.registryBusy)
                }
                HStack {
                    Button("Save registry", action: registryActions.save)
                        .disabled(!model.canSaveRegistry)
                    Button("Discard edits", action: registryActions.discard)
                        .disabled(!model.hasRegistryEdits || model.registryBusy)
                }
                Button("Export registry to Files") { prepareRegistryTransfer(sharing: false) }
                    .disabled(registryExportTask != nil || model.registryObservation == nil)
                Button("Share registry") { prepareRegistryTransfer(sharing: true) }
                    .disabled(registryExportTask != nil || model.registryObservation == nil)
                if model.canImportRegistry {
                    Button("Import registry from Files") { importingRegistry = true }
                }
                if let message = model.registryMessage {
                    Text(message).font(.footnote).accessibilityIdentifier("provider-registry-status")
                }
                if model.registryUnavailable {
                    Label("Registry observation unavailable; saved data is not inferred.", systemImage: "exclamationmark.triangle")
                        .accessibilityIdentifier("provider-registry-unavailable")
                    Button("Reconnect registry observation") {
                        Task { await model.appear() }
                    }
                }
            }

            if let review = model.fileReview {
                Section("Imported registry candidate") {
                    ForEach(review.plan.providerRegistryCandidate?.entries ?? [], id: \.id) { row in
                        Text(verbatim: row.name)
                    }
                    if model.uncertainFilePlan == nil {
                        Button("Save imported registry", action: model.saveFileReview).disabled(!model.canSaveFileReview)
                        Button("Discard import", role: .cancel, action: model.discardFileReview).disabled(model.registryBusy)
                    } else {
                        Button("Check original save", action: model.saveFileReview).disabled(!model.canSaveFileReview)
                    }
                }
            }

            Section("Provider availability and local capability") {
                if model.registryObservation == nil {
                    Text("Saved registry state has not been observed. Provider availability remains unknown.")
                } else if model.savedRows.isEmpty {
                    Text("No saved providers are available. An empty saved registry does not prove that providers are unavailable.")
                } else {
                    ForEach(model.savedRows.filter { !$0.isHidden }, id: \.id) { row in
                        Button(action: model.providerSelectionAction(for: row)) {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(row.name)
                                    Text("Saved provider; availability is checked separately.")
                                        .font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                if model.selectedRowID == row.id { Image(systemName: "checkmark") }
                            }
                        }
                        .accessibilityLabel("Select provider \(row.name)")
                        .accessibilityValue(model.selectedRowID == row.id ? "Selected" : "Not selected")
                        .accessibilityHint("Loads the M04 owner status and the scoped M02 configuration editor.")
                        .disabled(!model.canSelectRuntimeProvider || model.registryBusy || model.editorBusy || model.transitionBusy)
                    }
                }
                if let status = model.runtimeStatus {
                    Text("Runtime availability: \(availabilityLabel(status.availability))")
                        .accessibilityIdentifier("provider-runtime-availability")
                    capabilityRow("Implementation", status.localCapability.implementation)
                    capabilityRow("Technical qualification", status.localCapability.technicalQualification)
                    capabilityRow("Rights", status.localCapability.rights)
                    capabilityRow("Execution gates", status.localCapability.executionGates)
                    capabilityRow("Current owner authorization", status.localCapability.ownerAuthorization)
                } else {
                    Text("Local capability: unknown until M04 provides a current owner report.")
                        .accessibilityIdentifier("local-capability-unknown")
                }
                Text("Local execution is not initiated here. Unknown or blocked qualification, rights, gates, or owner authorization never enables it.")
                    .font(.footnote)
                if let message = model.runtimeMessage {
                    Text(message).font(.footnote).accessibilityIdentifier("provider-runtime-status")
                }
            }

            configurationEditor
            transitionSection
        }
        .navigationTitle("Provider settings")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.appear() }
        .onDisappear { model.disappear() }
        .confirmationDialog(
            "Discard this provider's unsaved candidate?",
            isPresented: Self.providerSwitchDismissalBinding(model: model, action: dismissProviderSwitch),
            titleVisibility: .visible
        ) {
            Button("Discard and select provider", role: .destructive, action: discardProviderSwitch)
            Button("Keep editing", role: .cancel, action: keepEditingProviderSwitch)
        } message: {
            Text("The candidate is not saved. Changing providers requires an explicit discard decision.")
        }
        .fileExporter(isPresented: $exportingRegistry, document: registryDocument,
                      contentType: .json, defaultFilename: "anisette-servers.json") { result in
            registryDocument = nil
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                model.reportRegistryFileExportFailure()
            }
        }
        .fileImporter(isPresented: $importingRegistry, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url): model.prepareFileReview(url)
            case .failure(let error) where (error as? CocoaError)?.code != .userCancelled:
                model.reportRegistryFileImportFailure()
            case .failure: break
            }
        }
        .sheet(item: $sharingRegistry) { transfer in
            ProviderRegistryActivityView(file: transfer.file)
        }
        .onDisappear {
            registryExportTask?.cancel()
            registryExportTask = nil
        }
        .accessibilityIdentifier("provider-settings-screen")
    }

    @ViewBuilder
    private var configurationEditor: some View {
        Section("Anisette configuration") {
            if let state = model.editorState {
                let actions = model.editorActions(for: state)
                Text("Editing the provider's account-scoped M02 candidate at revision \(state.baseSnapshotID.revision.rawValue). Saved and active revisions remain distinct.")
                    .font(.footnote)
                Picker("Editor mode", selection: Self.editorModeBinding(actions: actions)) {
                    Text("Interactive").tag(ConfigurationEditorViewMode.interactive)
                    Text("Raw JSON").tag(ConfigurationEditorViewMode.rawJSON)
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Configuration editor mode")
                .disabled(model.editorInputDisabled)
                if state.viewMode == .interactive {
                    ForEach(model.editorFields) { field in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(field.title).font(.caption)
                            TextField(
                                "Reset uses the accepted default",
                                text: Self.interactiveValueBinding(actions: actions, settingID: field.settingID)
                            )
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(model.editorInputDisabled)
                            .accessibilityLabel(field.title)
                            .accessibilityValue(model.pendingInteractiveValues[field.settingID] ?? field.value ?? "Default")
                            Button("Reset \(field.title)", action: { actions.resetInteractiveValue(field.settingID) })
                            .font(.caption)
                            .disabled(model.editorInputDisabled)
                        }
                    }
                    Button("Validate interactive candidate", action: actions.applyInteractiveEdits)
                    .disabled(model.editorInputDisabled || !model.hasUnvalidatedEditorInput)
                } else {
                    TextEditor(text: Self.rawJSONBinding(actions: actions))
                    .frame(minHeight: 180)
                    .font(.system(.body, design: .monospaced))
                    .disabled(model.editorInputDisabled)
                    .accessibilityLabel("Raw provider configuration JSON")
                    HStack {
                        Button("Decode and validate", action: actions.decodeRawJSON)
                        Button("Import as candidate", action: actions.importRawJSON)
                    }
                    .disabled(model.editorInputDisabled || !model.rawJSONNeedsValidation)
                    Text("Pasted JSON is a transient M02 candidate. It is not exported, persisted, or activated by decoding.")
                        .font(.footnote)
                }
                HStack {
                    Button("Save configuration", action: actions.save)
                        .disabled(!model.canSaveEditor || model.editorObservationUnavailable)
                }
                if let message = model.editorMessage {
                    Text(message).font(.footnote).accessibilityIdentifier("provider-configuration-status")
                }
                if model.editorRecoveryRequired {
                    Label(
                        "The M02 save outcome requires reconciliation. Keep this candidate and resolve the owner outcome before retrying.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .accessibilityIdentifier("provider-configuration-recovery-required")
                }
                if model.editorStale {
                    Label("This candidate is stale and cannot be submitted.", systemImage: "exclamationmark.triangle")
                        .accessibilityIdentifier("provider-configuration-stale")
                }
                if model.editorStale || model.editorObservationUnavailable {
                    Button("Discard and reload", action: actions.reload)
                        .disabled(model.editorRecoveryRequired || model.editorBusy || model.transitionBusy)
                }
            } else {
                Text("Select a saved provider to load its exact account-scoped configuration.")
            }
        }
    }

    private var transitionSection: some View {
        Section("Provider transition") {
            Text("A saved registry row is not provider trust or active selection. Remote activation requires the M04 owner to present its exact operator disclosure and collect foreground consent.")
                .font(.footnote)
            let previewAction = model.editorState.map {
                model.editorActions(for: $0).previewProviderChange
            } ?? {}
            Button("Preview remote provider change", action: previewAction)
                .disabled(model.transitionBusy || model.selectedRowID == nil || model.hasEditorEdits
                    || model.hasUnvalidatedEditorInput || model.editorStale
                    || model.editorRecoveryRequired || model.editorObservationUnavailable
                    || model.hasRegistryEdits || model.editorState?.isClosed != false)
            if let preview = model.transitionPreview {
                Text(preview.status.requiresDrain
                     ? "This change requires draining current provider work before activation."
                     : "M04 reports that no drain is required for this transition.")
                    .accessibilityIdentifier("provider-transition-drain-requirement")
                Button(
                    preview.status.requiresDrain ? "Drain and switch with M04 consent" : "Switch with M04 consent",
                    action: model.transitionConfirmationAction(for: preview)
                )
                .disabled(!model.canSubmitProviderTransition)
                .accessibilityHint("M04 owns consent, drain, activation, and uncertain-outcome recovery.")
                if !preview.status.isEligible {
                    Text("M04 has not verified current eligibility. Activation is disabled.")
                        .accessibilityIdentifier("provider-transition-ineligible")
                }
            }
            if let message = model.transitionMessage {
                Text(message).font(.footnote).accessibilityIdentifier("provider-transition-status")
            }
            if let state = model.transitionState {
                Text(transitionLabel(state))
                    .accessibilityIdentifier("provider-transition-state")
            }
        }
    }

    @MainActor
    private func prepareRegistryTransfer(sharing: Bool) {
        guard registryExportTask == nil else { return }
        registryExportTask = Task { @MainActor in
            defer { if !Task.isCancelled { registryExportTask = nil } }
            guard let file = await model.prepareOrdinaryRegistryExport(), !Task.isCancelled else { return }
            if sharing {
                sharingRegistry = ProviderRegistryShare(file: file)
            } else {
                registryDocument = ProviderRegistryDocument(bytes: file.bytes)
                exportingRegistry = true
            }
        }
    }

    @ViewBuilder
    private func registryRow(_ row: ProviderRegistryEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Provider name", text: registryNameBinding(row))
                .accessibilityLabel("Provider name")
            TextField("HTTPS or WSS endpoint", text: registryEndpointBinding(row))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("Provider endpoint")
            Toggle("Hidden from selection", isOn: registryHiddenBinding(row))
                .accessibilityHint("Hiding a row does not switch or release the active provider.")
            Button(
                "Remove \(row.name) from candidate",
                role: .destructive,
                action: model.registryRowActions(for: row)?.remove ?? {}
            )
        }
        .accessibilityElement(children: .contain)
    }

    private func registryNameBinding(_ row: ProviderRegistryEntry) -> Binding<String> {
        let actions = model.registryRowActions(for: row)
        return Binding(
            get: { actions?.name() ?? row.name },
            set: { actions?.setName($0) }
        )
    }

    private func registryEndpointBinding(_ row: ProviderRegistryEntry) -> Binding<String> {
        let actions = model.registryRowActions(for: row)
        return Binding(
            get: { actions?.endpoint() ?? row.endpoint.canonicalASCII },
            set: { actions?.setEndpoint($0) }
        )
    }

    private func registryHiddenBinding(_ row: ProviderRegistryEntry) -> Binding<Bool> {
        let actions = model.registryRowActions(for: row)
        return Binding(
            get: { actions?.isHidden() ?? row.isHidden },
            set: { actions?.setHidden($0) }
        )
    }

    private func capabilityRow(_ title: String, _ value: ProviderRequirementStatus) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(capabilityLabel(value)).foregroundColor(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(capabilityLabel(value))
    }

    private func availabilityLabel(_ availability: ProviderAvailability) -> String {
        switch availability {
        case .unknown: "Unknown"
        case .unavailable: "Unavailable"
        case .available: "Available"
        }
    }

    private func capabilityLabel(_ status: ProviderRequirementStatus) -> String {
        switch status {
        case .unknown: "Unknown"
        case .missing: "Missing"
        case .denied: "Denied"
        case .verified: "Verified"
        }
    }

    private func transitionLabel(_ state: ProviderTransitionState) -> String {
        switch state {
        case .prepared: "Prepared"
        case .awaitingConsent: "Awaiting consent"
        case .draining: "Draining"
        case .drained: "Drain confirmed"
        case .committing: "Activating"
        case .committed: "Activated"
        case .cancelled: "Cancelled"
        case .unavailable: "Unavailable"
        case .failed: "Failed"
        case .drainFailed: "Drain failed; resources remain protected"
        case .recoveryRequired: "Recovery required"
        case .cleanupRecoveryRequired: "Cleanup recovery required"
        }
    }
}


private struct ProviderRegistryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let bytes: Data

    init(bytes: Data) { self.bytes = bytes }

    init(configuration: ReadConfiguration) throws {
        // This document is export-only. Imports go through the scoped owner and bounded parser.
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

private struct ProviderRegistryShare: Identifiable {
    let id = UUID()
    let file: ProviderRegistryJSON
}

private struct ProviderRegistryActivityView: UIViewControllerRepresentable {
    let file: ProviderRegistryJSON

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let provider = NSItemProvider()
        provider.suggestedName = "anisette-servers.json"
        let bytes = file.bytes
        provider.registerDataRepresentation(forTypeIdentifier: UTType.json.identifier, visibility: .all) { completion in
            completion(bytes, nil)
            return nil
        }
        return UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: [provider]))
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
