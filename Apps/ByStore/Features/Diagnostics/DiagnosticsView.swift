import ByStoreDomain
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct DiagnosticsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .body) private var eventFontSize = 12.0
    @StateObject private var model: DiagnosticsPresentation
    @State private var work: Task<Void, Never>?
    @State private var importingLog = false
    @State private var importID: UUID?
    @State private var proposedName = ""
    @AccessibilityFocusState private var focusedEvent: Int?

    init(access: DiagnosticsAccess? = nil, scene: @escaping @MainActor () -> IdentityDecisionScene? = { nil }) {
        _model = StateObject(wrappedValue: DiagnosticsPresentation(access: access, scene: scene))
    }

    var body: some View {
        Form {
            Section {
                NavigationLink(destination: health) { Label("Health", systemImage: "heart.text.square") }
                    .accessibilityIdentifier("diagnostics-health")
                NavigationLink(destination: logs) { Label("Logs", systemImage: "text.alignleft") }
                    .accessibilityIdentifier("diagnostics-logs")
                NavigationLink(destination: resources) { Label("Bundle Resources", systemImage: "shippingbox") }
                    .accessibilityIdentifier("diagnostics-resources")
                NavigationLink(destination: storage) { Label("Storage & Maintenance", systemImage: "folder") }
                    .accessibilityIdentifier("diagnostics-storage")
            }
        }
        .navigationTitle("Diagnostics")
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                work?.cancel()
                model.suspend()
            }
        }
    }

    private var health: some View {
        Form {
            if model.isAvailable {
                Section("Health Checks") {
                    Button("Check Health") { perform { await model.readHealth() } }
                        .disabled(model.busy)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        ForEach(model.healthReadings(), id: \.probe) { reading in
                            VStack(alignment: .leading) {
                                Text(probeLabel(reading.probe))
                                Text(reading.status).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            } else {
                unavailable("Health checks need an authorized diagnostics owner for this scope.",
                            id: "diagnostics-health-unavailable")
            }
            status
        }
        .navigationTitle("Health")
        .onDisappear(perform: cancelWork)
    }

    private var logs: some View {
        Form {
            if model.hasLogs {
                logSource
                Section("Log Display") {
                    Toggle("Show Timestamps", isOn: Binding(get: { model.logs.settings.showTimestamp },
                                                           set: { model.setTimestamps($0) }))
                        .accessibilityIdentifier("diagnostics-log-timestamps")
                    HStack {
                        Button { model.adjustFont(larger: false) } label: { Image(systemName: "textformat.size.smaller") }
                            .accessibilityLabel("Decrease Log Text Size")
                            .disabled(model.logs.settings.fontSize <= ConsoleLogSessionSettings.minimumFontSize)
                        Spacer()
                        Text("Text size \(Int(model.logs.settings.fontSize))")
                        Spacer()
                        Button { model.adjustFont(larger: true) } label: { Image(systemName: "textformat.size.larger") }
                            .accessibilityLabel("Increase Log Text Size")
                            .disabled(model.logs.settings.fontSize >= ConsoleLogSessionSettings.maximumFontSize)
                    }
                    .buttonStyle(.borderless)
                    TextField("Search Events", text: Binding(get: { model.logs.search }, set: { model.updateSearch($0) }))
                        .accessibilityIdentifier("diagnostics-log-search")
                }
                logEvents
            } else {
                unavailable("Log sources need an authorized diagnostics owner for this scope.",
                            id: "diagnostics-logs-unavailable")
            }
            if model.canExport {
                Section("Protected Export") {
                    Button("Export Sanitized Diagnostics") { perform { await model.exportDiagnostics() } }
                        .accessibilityHint("Reviews consent and a protected destination with the diagnostics owner.")
                }
            }
            if model.exportConfirmed { Text("Protected diagnostic export confirmed.") }
            if model.canReadExportOutcome {
                Button("Check Original Export Outcome") { perform { await model.readExportOutcome() } }
            }
            status
        }
        .navigationTitle("Logs")
        .fileImporter(isPresented: $importingLog, allowedContentTypes: [.log, .plainText]) { result in
            let selection = importID
            importID = nil
            guard let selection, case .success(let url) = result,
                  let file = try? ImportedLogFileReference(url: url) else { return }
            perform { await model.readLogs(.imported(url: file), importID: selection) }
        }
        .onDisappear(perform: cancelWork)
    }

    private var logSource: some View {
        Section {
            Button("Console") { perform { await model.readLogs(.console) } }
                .accessibilityAddTraits(model.logs.settings.activeSource == .console ? .isSelected : [])
            Button("Widget") { perform { await model.readLogs(.widget) } }
                .accessibilityAddTraits(model.logs.settings.activeSource == .widget ? .isSelected : [])
            Button("Open Log File…") {
                importID = model.prepareLogImport()
                importingLog = importID != nil
            }
            Button("Refresh Current Source") {
                let source = model.logs.settings.activeSource
                perform { await model.readLogs(source) }
            }
        } header: {
            Text("Log Source")
        } footer: {
            Text("Manage logging and per-operation preferences in Developer Options.")
        }
        .disabled(model.busy)
    }

    private var logEvents: some View {
        Section("Events") {
            if let snapshot = model.logs.snapshot {
                ScrollViewReader { proxy in
                    if !model.logs.search.isEmpty {
                        let count = model.logs.matches.count
                        Text(count == 0 ? "No matches" : "Match \(model.logs.match + 1) of \(count)")
                            .accessibilityIdentifier("diagnostics-log-match")
                        Button("Previous Match") { revealMatch(forward: false, in: proxy) }
                            .disabled(count < 2)
                        Button("Next Match") { revealMatch(forward: true, in: proxy) }
                            .disabled(count == 0)
                    }
                    ForEach(snapshot.events.indices, id: \.self) { index in
                        let event = snapshot.events[index]
                        VStack(alignment: .leading) {
                            Text(model.logs.label(for: event))
                            if model.logs.settings.showTimestamp {
                                Text(PresentationFormatting.time(event.occurredAt, locale: locale))
                            }
                        }
                        .id(index)
                        .font(.system(size: eventFontSize * model.logs.settings.fontSize / 12, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityElement(children: .combine)
                        .accessibilityFocused($focusedEvent, equals: index)
                    }
                }
                if snapshot.events.isEmpty { Text("No events in this source.") }
            } else {
                Text("Choose a log source.")
            }
        }
    }

    private func revealMatch(forward: Bool, in proxy: ScrollViewProxy) {
        model.moveLogMatch(forward: forward)
        if let match = model.logs.selectedMatch {
            proxy.scrollTo(match, anchor: .center)
            focusedEvent = match
        }
    }

    private var resources: some View {
        Form {
            if model.hasResources {
                Button("Inspect Selected Bundle") { perform { await model.readResources() } }
                    .disabled(model.busy)
                if let manifest = model.resources.manifest {
                    Section("Bundle Manifest") {
                        Text(PresentationFormatting.bundleComponents(manifest.targets.count, locale: locale))
                        Text("\(PresentationFormatting.bytes(manifest.expandedByteCount, locale: locale)) expanded bytes")
                        ForEach(manifest.targets, id: \.path) { target in
                            DisclosureGroup {
                                ForEach(target.resources, id: \.path) { resource in
                                    VStack(alignment: .leading) {
                                        Text(resource.path.rawValue)
                                        Text("\(PresentationFormatting.bytes(resource.byteCount, locale: locale)) bytes")
                                            .foregroundStyle(.secondary)
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(componentLabel(target.kind))
                                    Text(PresentationFormatting.resources(target.resources.count, locale: locale))
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
            } else {
                unavailable("Select a bundle through the artifact owner to inspect its resources.",
                            id: "diagnostics-resources-unavailable")
            }
            status
        }
        .navigationTitle("Bundle Resources")
        .onDisappear(perform: cancelWork)
    }

    private var storage: some View {
        Form {
            if model.hasExplorer {
                explorer
                if model.canMaintain && !model.explorer.selected.isEmpty { fileActions }
            } else {
                unavailable("Storage inspection needs an authorized protected root for this scope.",
                            id: "diagnostics-storage-unavailable")
            }
            if model.hasSelectedMaintenance() {
                Section("Owner Maintenance") {
                    Button("Review Selected Maintenance") { model.reviewSelectedMaintenance() }
                        .disabled(!model.canMaintain)
                }
            }
            if let review = model.review {
                Section(review.title) {
                    Text("\(review.count) selected items. The owner will review the exact request.")
                    ForEach(Array(review.names.enumerated()), id: \.offset) { _, name in Text(name.value) }
                    if let destination = review.destination { Text("Destination: \(destination.value)") }
                    if let name = review.newName { Text("New name: \(name.value)") }
                    Button("Continue to Owner Review", role: .destructive) {
                        perform { await model.confirmMaintenance(review.id) }
                    }
                    .disabled(model.busy)
                    Button("Cancel Review", role: .cancel) { model.dismissReview() }
                }
            }
            if model.busy {
                Button("Cancel Remaining Work", role: .cancel, action: cancelWork)
                    .accessibilityHint("An action the owner already committed keeps its outcome.")
            }
            if !model.maintenanceResults.isEmpty {
                Section("Owner Outcomes") {
                    ForEach(Array(model.maintenanceResults.enumerated()), id: \.element.actionID) { index, result in
                        VStack(alignment: .leading) {
                            if model.maintenanceNames.indices.contains(index) {
                                Text(model.maintenanceNames[index].value)
                            } else {
                                Text("Item \(index + 1)")
                            }
                            Text(resultLabel(result.outcome)).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if model.canReadOutcome {
                Button("Check Original Outcome") { perform { await model.readMaintenanceOutcome() } }
            }
            status
        }
        .navigationTitle("Storage & Maintenance")
        .onDisappear(perform: cancelWork)
    }

    private var explorer: some View {
        Section {
            if !model.explorer.directories.isEmpty {
                Button("Parent Folder") { perform { await model.readFiles(back: true) } }
                    .disabled(model.busy)
            }
            Button("Read Current Folder") { perform { await model.readFiles() } }
                .disabled(model.busy)
            if model.explorer.needsRefresh {
                Text("Read the current folder before selecting more items.")
            } else {
                ForEach(model.explorer.entries, id: \.reference.id) { item in
                    HStack {
                        Button {
                            model.selectFile(item.reference.id)
                        } label: {
                            Label(item.name.value, systemImage: model.explorer.selected.contains(item.reference.id)
                                  ? "checkmark.circle.fill" : "circle")
                        }
                        .accessibilityAddTraits(model.explorer.selected.contains(item.reference.id) ? .isSelected : [])
                        Spacer()
                        if item.kind == .directory {
                            Button("Open") { perform { await model.readFiles(open: item.reference.id) } }
                                .accessibilityLabel("Open \(item.name.value)")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.busy)
                }
                if model.explorer.hasListing && model.explorer.entries.isEmpty { Text("This folder is empty.") }
                if model.explorer.entries.count == ExplorerQuery.maximumEntries {
                    Text("Showing the owner’s bounded listing.")
                }
            }
        } header: {
            if let directory = model.explorer.directories.last {
                Text(verbatim: directory.name.value)
            } else {
                Text("Protected Files")
            }
        }
    }

    private var fileActions: some View {
        Section("Selected Items") {
            Text(PresentationFormatting.selectedItems(model.explorer.selected.count, locale: locale))
            if model.explorer.selected.count == 1 {
                TextField("New Name", text: $proposedName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Review Rename") { model.reviewFileChange(.rename(proposedName)) }
                    .disabled(proposedName.isEmpty)
            }
            Menu("Review Copy to Folder") {
                ForEach(model.explorer.entries.filter { $0.kind == .directory }, id: \.reference.id) { item in
                    Button(item.name.value) {
                        model.reviewFileChange(.copy(to: item.reference.id,
                                                     name: proposedName.isEmpty || model.explorer.selected.count != 1
                                                        ? nil : proposedName))
                    }
                    .disabled(model.explorer.selected.contains(item.reference.id))
                }
            }
            .disabled(!model.explorer.entries.contains { $0.kind == .directory })
            Button("Review Deletion", role: .destructive) { model.reviewFileChange(.delete) }
        }
    }

    @ViewBuilder private var status: some View {
        if model.busy { ProgressView("Waiting for the owner") }
        if let failure = model.failure {
            Text(message(failure)).accessibilityIdentifier("diagnostics-status")
        }
        if model.recoveryRequired {
            Text("The original outcome needs verification. Review it before repeating the action.")
                .accessibilityIdentifier("diagnostics-recovery-required")
        }
    }

    private func unavailable(_ details: LocalizedStringKey, id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Unavailable", systemImage: "info.circle")
            Text(details).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private func componentLabel(_ kind: ArtifactTargetKind) -> LocalizedStringKey {
        switch kind {
        case .mainApplication: "Application"
        case .appExtension: "App Extension"
        case .nestedCode: "Nested code"
        }
    }

    private func probeLabel(_ probe: HealthProbe) -> LocalizedStringKey {
        switch probe {
        case .account: "Account"
        case .certificate: "Certificate"
        case .device: "Device"
        case .route: "Connection route"
        case .backend: "Backend"
        case .storage: "Storage"
        case .configuration: "Configuration"
        }
    }

    private func message(_ failure: FailureCode) -> LocalizedStringKey {
        switch failure {
        case .cancelled, .userRejected: "The action was cancelled."
        case .staleGeneration: "The selected scope or revision changed. Read the current owner state."
        case .deadlineExceeded: "The request expired. Read the current owner state."
        case .conflictingIdentity, .duplicateIdentity: "A conflicting item exists. Choose a different name or selection."
        case .invalidInput: "The input is invalid or exceeds the supported limits."
        case .integrityFailure: "The owner response could not be verified."
        case .partialEffect, .unknownOutcome: "The original outcome needs verification."
        default: "The owner could not complete this request."
        }
    }

    private func resultLabel(_ outcome: MaintenanceActionOutcome) -> LocalizedStringKey {
        switch outcome {
        case .committed: "Confirmed"
        case .failed(let failure): message(failure.code)
        case .partial: "Partial result. Check original outcome."
        case .unknown: "Outcome unknown. Check original outcome."
        }
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        guard !model.busy else { return }
        work?.cancel()
        work = Task { await action() }
    }

    private func cancelWork() { work?.cancel() }
}
