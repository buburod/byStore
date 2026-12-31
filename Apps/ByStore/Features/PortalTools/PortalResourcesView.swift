import SwiftUI
import ByStoreDomain

struct PortalResourcesView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: PortalResourcesPresentationModel
    private let context: PortalResourcesContext?
    private let history: PortalResourceHistory?

    init(context: PortalResourcesContext?, access: PortalResourcesAccess?, history: PortalResourceHistory? = nil,
         scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?) {
        self.context = context
        self.history = history
        _model = StateObject(wrappedValue: PortalResourcesPresentationModel(access: access, scene: scene))
    }

    var body: some View {
        let refresh = model.refreshAction()
        let show = model.collectionAction()
        Form {
            if let context, context == model.context {
                team(context)
                Section("Resources") {
                    Picker("Resource type", selection: Binding(get: { model.kind }, set: { _ = show($0) })) {
                        ForEach(model.resourceKinds, id: \.self) { kind in
                            Text(kind.portalTitle).tag(kind)
                        }
                    }
                    inventoryStatus
                    ForEach(model.inventory?.resources ?? model.stagedResources, id: \.key) { resource in
                        resourceRow(resource)
                    }
                    if model.phase == .more {
                        let load = model.paginationAction()
                        Button("Load next page") { _ = load() }
                            .accessibilityIdentifier("portal-load-next")
                    }
                    Button("Refresh inventory") { _ = refresh() }
                        .accessibilityIdentifier("portal-refresh")
                }
                if let selected = model.selected {
                    resourceDetails(selected)
                }
                if model.kind != .certificate { previews }
                if let preview = model.preview { previewDetails(preview) }
                if let history = model.history { operationHistory(history) }
            } else if context == nil {
                Section {
                    Label("Choose a verified account and team in Accounts.", systemImage: "person.crop.circle.badge.exclamationmark")
                        .accessibilityIdentifier("portal-context-unavailable")
                }
            } else {
                ProgressView("Opening Developer Portal")
            }
        }
        .navigationTitle("Developer Portal")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("portal-resource-tools")
        .task(id: context) {
            if scenePhase == .active { start() }
        }
        .onChange(of: history) { model.applyHistory($0) }
        .onChange(of: scenePhase) { phase in
            if phase == .active { start() }
            else { model.disappear() }
        }
        .onDisappear { model.disappear() }
    }

    private func start() {
        _ = model.appear(context)
        model.applyHistory(history)
    }

    private func team(_ context: PortalResourcesContext) -> some View {
        Section("Account and team") {
            if let account = context.accountName {
                value("Account", account)
            }
            value("Team", context.membership.displayName)
            value("Developer program", context.membership.program.portalTitle)
            if context.membership.quotaEvidence.isEmpty {
                value("Team quota", "Unavailable")
            } else {
                ForEach(context.membership.quotaEvidence.sorted(by: quotaOrder), id: \.self) { evidence in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reported team quota").font(.subheadline)
                        if let limit = evidence.limit { value("Reported limit", limit.formatted()) }
                        if let value = evidence.observedValue { self.value("Reported value", value.formatted()) }
                        Text(evidence.observedAt, format: .dateTime)
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private func quotaOrder(_ lhs: TeamQuotaEvidence, _ rhs: TeamQuotaEvidence) -> Bool {
        if lhs.code != rhs.code { return lhs.code.rawValue < rhs.code.rawValue }
        return lhs.observedAt > rhs.observedAt
    }

    @ViewBuilder
    private var inventoryStatus: some View {
        switch model.phase {
        case .inactive:
            if model.inventory == nil { Text("Inventory has not been loaded.") }
        case .unavailable:
            Text("Portal reads are unavailable in this session.")
        case .loading:
            ProgressView("Loading " + model.kind.portalTitle.lowercased())
        case .more:
            Text("This observation has more pages.")
        case .current:
            if model.inventory?.resources.isEmpty == true { Text("No resources in this team.") }
        case .failed(let issue):
            Text(issue.message).accessibilityIdentifier("portal-inventory-error")
        }

        if let inventory = model.inventory {
            Text(model.canSelect ? "Observed \(inventory.fetchedAt.formatted())"
                 : "Previous inventory from \(inventory.fetchedAt.formatted())")
                .font(.footnote).foregroundColor(.secondary)
                .accessibilityIdentifier("portal-inventory-provenance")
        }
    }

    private func resourceRow(_ resource: PortalResource) -> some View {
        Button(action: model.selectionAction(resource)) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: resource.portalDisplayName)
                    Text(verbatim: resource.portalIdentifier)
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                if model.selected?.key == resource.key {
                    Image(systemName: "checkmark").accessibilityLabel("Selected")
                }
            }
        }
        .disabled(!model.canSelect)
        .accessibilityHint("Shows this exact Portal resource.")
    }

    private func resourceDetails(_ resource: PortalResource) -> some View {
        Section("Resource details") {
            if !model.canSelect {
                Text("Previous resource details").font(.caption).foregroundColor(.secondary)
            }
            value("Resource", resource.portalDisplayName)
            value("Portal identifier", resource.key.resourceID.rawValue)
            value("Remote revision", resource.hasServerRevision ? "Server revision reported" : "Unversioned observation")
            switch resource {
            case .device(let device):
                value("Device identifier", device.identifier.rawValue)
                value("Registration", device.status.portalTitle)
            case .appID(let appID):
                value("Bundle identifier", appID.bundleIdentifier.rawValue)
                if appID.capabilities.isEmpty { value("Capabilities", "Unavailable") }
                else {
                    ForEach(appID.capabilities, id: \.identifier) { ability in
                        value(ability.identifier.rawValue, ability.enabled ? "Enabled in observation" : "Disabled in observation")
                    }
                }
                relationships("App groups", keys: appID.appGroupKeys)
            case .appGroup(let group):
                value("Group identifier", group.identifier.rawValue)
                value("Associated App IDs", "Complete relationship evidence unavailable")
            case .profile(let profile):
                if let uuid = profile.profileUUID { value("Profile identifier", uuid.uuidString) }
                if let expiry = profile.expiresAt {
                    value("Expiration", expiry.formatted())
                    if let observed = model.inventory?.fetchedAt, expiry <= observed {
                        Text("Expired at observation").font(.footnote).foregroundColor(.secondary)
                    }
                }
                value("Profile status", "Usability unavailable")
                value("App ID bundle", profile.bundleIdentifier?.rawValue ?? "Unavailable")
                relationships("Devices", keys: profile.deviceKeys)
                relationships("App groups", keys: profile.appGroupKeys)
                if profile.certificateKeys.isEmpty && !profile.certificateIDs.isEmpty {
                    VStack(alignment: .leading) {
                        Text("Observed certificate fingerprints")
                        ForEach(profile.certificateIDs, id: \.self) { id in
                            Text(verbatim: String(id.digest.hex.suffix(12)).uppercased())
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                } else {
                    relationships("Certificates", keys: profile.certificateKeys)
                }
            case .certificate(let certificate):
                let status = certificate.status == .unknown ? "Unavailable" : certificate.status.rawValue.capitalized
                value("Reported status", status)
                if let expiry = certificate.expiresAt { value("Reported expiration", expiry.formatted()) }
            }
        }
        .accessibilityIdentifier("portal-resource-details")
    }

    @ViewBuilder
    private func relationships(_ title: String, keys: [PortalResourceKey]) -> some View {
        if keys.isEmpty {
            value(title, "Unavailable")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title)
                ForEach(keys, id: \.self) { key in
                    Text(verbatim: key.resourceID.rawValue).font(.footnote).foregroundColor(.secondary)
                }
                Text("Observed relationships. Completeness is unavailable.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private var previews: some View {
        Section("Operation previews") {
            previewButton(.create)
            if model.selected != nil {
                previewButton(.edit)
                previewButton(.remove)
                if model.kind == .device { previewButton(.disableDevice) }
                if case .appID(let appID) = model.selected {
                    if model.observedAssociationGroups.isEmpty {
                        previewButton(.associate)
                    } else {
                        ForEach(model.observedAssociationGroups, id: \.key) { group in
                            previewButton(.associateGroup(group.key), detail: group.identifier.rawValue)
                        }
                    }
                    ForEach(appID.appGroupKeys, id: \.self) { key in
                        previewButton(.dissociate(key), detail: key.resourceID.rawValue)
                    }
                }
                if model.kind == .profile { previewButton(.downloadProfile) }
            }
            if model.kind == .profile, model.inventory?.resources.isEmpty == false {
                previewButton(.removeAllProfiles)
            }
            if model.kind == .appID {
                Text("The legacy free-account App ID deletion preference is inactive.")
                    .font(.footnote).foregroundColor(.secondary)
                    .accessibilityIdentifier("portal-inert-legacy-deletion")
            }
        }
    }

    private func previewButton(_ action: PortalPreviewAction, detail: String? = nil) -> some View {
        Button(action: model.previewAction(action)) {
            VStack(alignment: .leading) {
                Text(action.title)
                if let detail { Text(verbatim: detail).font(.caption).foregroundColor(.secondary) }
            }
        }
        .disabled(!model.canSelect)
    }

    private func previewDetails(_ preview: PortalResourcePreview) -> some View {
        Section(preview.action.title) {
            if let resource = preview.resource { value("Selected resource", resource.portalIdentifier) }
            else { value("Resource type", preview.kind.portalTitle) }
            if let count = preview.affectedCount { value("Profiles in this inventory", count.formatted()) }
            if case .associateGroup(let key) = preview.action { value("Group to link", key.resourceID.rawValue) }
            if case .dissociate(let key) = preview.action { value("Group to unlink", key.resourceID.rawValue) }
            if preview.warnsAboutLastObservedGroup {
                Label("This is the last group in the current observation.", systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("portal-last-observed-group")
            }
            Text(preview.action.explanation)
            Text(preview.availability).foregroundColor(.secondary)
            Button("Close preview") { model.dismissPreview(preview) }
        }
        .accessibilityIdentifier("portal-operation-preview")
    }

    private func operationHistory(_ history: PortalResourceHistory) -> some View {
        let states = history.itemStates
        return Section("Owner operation history") {
            Text(history.message)
            ForEach(states.keys.sorted(by: { ($0.kind.rawValue, $0.resourceID.rawValue) < ($1.kind.rawValue, $1.resourceID.rawValue) }),
                    id: \.self) { key in
                value(key.resourceID.rawValue, states[key].map(itemStatus) ?? "Outcome unavailable")
            }
        }
    }

    private func itemStatus(_ state: PortalResourceState) -> String {
        switch state {
        case .present: "Reported present"
        case .absent: "Reported absent"
        case .unknown: "Outcome unavailable"
        }
    }

    private func value(_ label: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label).font(.subheadline)
            Text(verbatim: detail).font(.footnote).foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension PortalResourceKind {
    var portalTitle: String {
        switch self {
        case .device: "Devices"
        case .appID: "App IDs"
        case .appGroup: "App groups"
        case .profile: "Provisioning profiles"
        case .certificate: "Certificates"
        }
    }
}

private extension AppleDeveloperProgram {
    var portalTitle: String {
        switch self {
        case .free: "Free account"
        case .paid: "Paid developer program"
        case .unknown: "Program unavailable"
        }
    }
}

private extension PortalDeviceStatus {
    var portalTitle: String {
        switch self {
        case .enabled: "Enabled"
        case .disabled: "Disabled"
        case .unknown: "State unavailable"
        }
    }
}

private extension PortalResource {
    var portalDisplayName: String {
        switch self {
        case .device(let value): value.displayName.rawValue
        case .appID(let value): value.displayName.rawValue
        case .appGroup(let value): value.displayName.rawValue
        case .profile(let value): value.bundleIdentifier?.rawValue ?? "Provisioning profile"
        case .certificate: "Certificate"
        }
    }

    var portalIdentifier: String {
        switch self {
        case .device(let value): value.identifier.rawValue
        case .appID(let value): value.bundleIdentifier.rawValue
        case .appGroup(let value): value.identifier.rawValue
        case .profile, .certificate: key.resourceID.rawValue
        }
    }

    var hasServerRevision: Bool {
        let version: PortalResourceVersion
        switch self {
        case .device(let value): version = value.version
        case .appID(let value): version = value.version
        case .appGroup(let value): version = value.version
        case .profile(let value): version = value.version
        case .certificate(let value): version = value.version
        }
        if case .server = version { return true }
        return false
    }
}
