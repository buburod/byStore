import SwiftUI
import UniformTypeIdentifiers
import ByStoreDomain

struct BundleCustomizationView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: BundleCustomizationModel

    init(
        subject: BundleEditorSubject, access: BundleCustomizationAccess,
        scene: @escaping @MainActor () -> IdentityDecisionScene?
    ) {
        _model = StateObject(wrappedValue: BundleCustomizationModel(subject: subject, access: access, scene: scene))
    }

    var body: some View {
        let dialog = model.anchor.flatMap { model.snapshot?.usesSheet(for: $0.kind) == false ? $0 : nil }
        return List {
            if model.isBusy, model.anchor == nil { ProgressView("Reading or saving customization") }
            if let issue = model.issue { Text(issue.message).accessibilityAddTraits(.updatesFrequently) }
            if model.didSave { Text("Saved for the next eligible operation").accessibilityAddTraits(.updatesFrequently) }
            if model.unresolved != nil {
                Button("Verify Earlier Save") { model.reconcile() }.disabled(model.isBusy)
            } else {
                if let snapshot = model.snapshot {
                    targets(snapshot)
                    if let target = snapshot.targets.first(where: { $0.path == model.selection }) {
                        Section("Editors") {
                            ForEach(BundleEditorKind.allCases) { kind in
                                if model.offers(kind, for: target) {
                                    Button(kind.title) { model.begin(kind) }
                                        .disabled(!model.canEdit(kind, target: target))
                                }
                            }
                        }
                        .disabled(model.isBusy)
                    }
                }
                Button("Reload Customization") { model.reload() }.disabled(model.isBusy)
            }
        }
        .navigationTitle("Bundle Customization")
        .accessibilityIdentifier("bundle-customization")
        .accessibilityHidden(dialog != nil)
        .disabled(dialog != nil)
        .overlay {
            if let dialog, let snapshot = model.snapshot {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea().accessibilityHidden(true)
                    panel(for: dialog, snapshot: snapshot)
                        .padding(.vertical, 16)
                        .frame(maxWidth: 520, maxHeight: 580)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .padding()
                        .accessibilityAddTraits(.isModal)
                }
            }
        }
        .sheet(item: Binding(
            get: { model.anchor.flatMap { model.snapshot?.usesSheet(for: $0.kind) == true ? $0 : nil } },
            set: { if $0 == nil, model.anchor.map({ model.snapshot?.usesSheet(for: $0.kind) == true }) == true {
                model.endEdit()
            } }
        )) { anchor in
            if let snapshot = model.snapshot { panel(for: anchor, snapshot: snapshot) }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { model.reload() }
            else { model.disappear() }
        }
        .onDisappear { model.disappear() }
    }

    private func targets(_ snapshot: BundleEditorSnapshot) -> some View {
        Section("Bundles") {
            ForEach(snapshot.targets, id: \.path) { target in
                Button { model.select(target.path) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: target.effectiveBundleID.rawValue)
                            Text(verbatim: target.path.rawValue).font(.footnote).foregroundColor(.secondary)
                        }
                        Spacer()
                        if target.path == model.selection { Image(systemName: "checkmark").accessibilityHidden(true) }
                    }
                }
                .accessibilityAddTraits(target.path == model.selection ? .isSelected : [])
            }
        }
    }

    private func panel(for anchor: BundleEditAnchor, snapshot: BundleEditorSnapshot) -> some View {
        BundleCustomizationPanel(model: model, anchor: anchor, snapshot: snapshot)
            .id(anchor.operation.operationID)
    }
}

private struct BundleCustomizationPanel: View {
    @ObservedObject var model: BundleCustomizationModel
    let anchor: BundleEditAnchor
    let snapshot: BundleEditorSnapshot

    @State private var document = ""
    @State private var documentLoaded = false
    @State private var bundleIdentifier = ""
    @State private var appendTeamID = true
    @State private var extensionPolicy = M08AppExtensionCustomization.promptUser
    @State private var pickingFile = false
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text(anchor.kind.title)
                .font(.headline)
                .padding()
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            Form {
                Section("Target") {
                    Text(verbatim: anchor.target.effectiveBundleID.rawValue)
                    Text(verbatim: anchor.target.path.rawValue).font(.footnote)
                }
                if let issue = model.issue { Text(issue.message).accessibilityAddTraits(.updatesFrequently) }
                if let preview = model.preview {
                    Section("Review") {
                        Text("Save these settings for the next eligible operation?")
                        reviewDetails(preview)
                        Button("Save Customization") { model.save(preview) }
                            .accessibilityIdentifier("save-bundle-customization")
                    }
                } else {
                    editor.disabled(model.isBusy)
                    if model.isBusy { ProgressView("Checking with the owner") }
                }
            }
            Button("Cancel Editing", role: .cancel) { model.endEdit() }
                .padding()
        }
        .onAppear {
            let bundle = anchor.target
            do {
                switch anchor.kind {
                case .propertyList:
                    let values = snapshot.artifacts.propertyListOverrides?
                        .first { $0.bundleIdentifier == bundle.originalBundleID }
                    document = try BundleEditorDocument.propertyListText(values?.values ?? [:])
                    documentLoaded = true
                case .entitlements:
                    let values = snapshot.provisioning.entitlementOverrides?
                        .first { $0.bundleIdentifier == bundle.effectiveBundleID }
                    document = try BundleEditorDocument.entitlementsText(values?.requestedEntitlements.entries ?? [])
                    documentLoaded = true
                case .identifier: bundleIdentifier = snapshot.provisioning.customBundleIdentifier?.rawValue ?? ""
                case .extensions: extensionPolicy = snapshot.extensionPolicy
                case .profile, .icon: break
                }
            } catch { model.report(error, for: anchor) }
            titleFocused = true
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: inputTypes) { result in
            switch result {
            case .success(let url): model.prepareFile(url, for: anchor)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { model.report(error, for: anchor) }
            }
        }
    }

    private var inputTypes: [UTType] {
        anchor.kind == .icon ? [.image] : [UTType(filenameExtension: "mobileprovision") ?? .data]
    }

    @ViewBuilder
    private var editor: some View {
        switch anchor.kind {
        case .propertyList, .entitlements:
            TextEditor(text: $document)
                .font(.body.monospaced())
                .frame(minHeight: 150)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .accessibilityLabel("XML property list")
                .disabled(!documentLoaded)
            Button("Review Changes") {
                prepare {
                    switch anchor.kind {
                    case .propertyList: try BundleEditorDocument.propertyList(document, target: anchor.target)
                    default: try BundleEditorDocument.entitlements(document, target: anchor.target)
                    }
                }
            }
            .disabled(!documentLoaded)
            Button("Remove Saved Overrides", role: .destructive) {
                model.prepare(anchor.kind == .propertyList ? .propertyList(nil) : .entitlements(nil), for: anchor)
            }
        case .identifier:
            TextField("Bundle identifier", text: $bundleIdentifier)
                .textInputAutocapitalization(.never).disableAutocorrection(true)
            Toggle("Append team ID for this operation", isOn: $appendTeamID)
            Button("Review Bundle Identifier") {
                model.prepare(.identifier(bundleIdentifier.isEmpty ? nil : EffectiveBundleID(rawValue: bundleIdentifier),
                                          appendTeamID: appendTeamID), for: anchor)
            }
        case .profile:
            let assigned = snapshot.provisioning.profileHint(for: anchor.target.effectiveBundleID)
            if let choices = snapshot.profiles[anchor.target.path], !choices.isEmpty {
                Section("Available Profiles") {
                    ForEach(choices) { choice in
                        Button {
                            model.prepare(.profile(.assign(choice)), for: anchor)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: choice.name.value)
                                Text(choice.expiresAt, style: .date).font(.footnote)
                                if choice.uuid == assigned { Text("Saved assignment").font(.footnote) }
                            }
                        }
                        .accessibilityHint("Checks this profile for the selected bundle.")
                    }
                }
            }
            Button("Import Profile File") { pickingFile = true }
            if assigned != nil || snapshot.provisioning.protectedProfileOverrides?
                .contains(where: { $0.bundleIdentifier == anchor.target.effectiveBundleID }) == true {
                Button("Remove Saved Profile", role: .destructive) { model.prepare(.profile(.remove), for: anchor) }
            }
        case .icon:
            if snapshot.artifacts.alternateIcon.hasProtectedPNGReference { Text("A custom icon is saved.") }
            Button("Choose Icon Image") { pickingFile = true }
            if snapshot.artifacts.alternateIcon.hasProtectedPNGReference {
                Button("Remove Saved Icon", role: .destructive) { model.prepare(.icon(nil), for: anchor) }
            }
        case .extensions:
            Picker("Extension policy", selection: $extensionPolicy) {
                ForEach(M08AppExtensionCustomization.allCases, id: \.self) { policy in
                    Text(extensionTitle(policy)).tag(policy)
                }
            }
            Button("Review Extension Policy") { model.prepare(.extensions(extensionPolicy), for: anchor) }
        }
    }

    @ViewBuilder
    private func reviewDetails(_ preview: BundleEditorPreview) -> some View {
        switch preview.change {
        case .propertyList(.some(let overrides)):
            Text("\(overrides.values.count) top-level keys")
            reviewDocument
        case .entitlements(.some(let overrides)):
            Text("\(overrides.requestedEntitlements.entries.count) requested entitlements")
            reviewDocument
        case .identifier(_, let appendTeam):
            if case .provisioning(let plan, _) = preview.evidence,
               let target = plan.targets.first(where: { $0.path == anchor.target.path }) {
                Text(verbatim: target.effectiveBundleID.rawValue)
                Text(appendTeam ? "Append the team ID" : "Keep the identifier without a team suffix")
            }
        case .profile(.assign(let choice)):
            Text(verbatim: choice.name.value)
            Text(choice.expiresAt, style: .date)
        case .profile(.importProtected(let candidate, _)):
            Text("Imported profile")
            Text(candidate.profile.expiresAt, style: .date)
        case .icon(.some(let icon)):
            if let width = icon.pixelWidth, let height = icon.pixelHeight {
                Text("Protected PNG, \(width) × \(height) pixels")
            }
        case .extensions(let policy):
            Text(extensionTitle(policy))
        case .propertyList(nil), .entitlements(nil), .profile(.remove), .icon(nil):
            Text("Remove the saved override for this target.")
        }
    }

    private var reviewDocument: some View {
        let excerpt = document.prefix(2_000)
        return VStack(alignment: .leading) {
            if excerpt.endIndex != document.endIndex { Text("Document excerpt").font(.caption) }
            Text(verbatim: String(excerpt)).font(.footnote.monospaced()).textSelection(.enabled)
        }
    }

    private func prepare(_ candidate: () throws -> BundleEditorChange) {
        do { model.prepare(try candidate(), for: anchor) }
        catch { model.report(error, for: anchor) }
    }

    private func extensionTitle(_ policy: M08AppExtensionCustomization) -> String {
        switch policy {
        case .promptUser: "Ask each time"
        case .removeAll: "Remove extensions"
        case .keepAll: "Keep extensions"
        case .useMainProfile: "Use the main app profile where compatible"
        }
    }
}

extension BundleEditAnchor: Identifiable {
    var id: OperationID { operation.operationID }
}

extension BundleEditorSubject: Identifiable {
    var id: Self { self }
}
