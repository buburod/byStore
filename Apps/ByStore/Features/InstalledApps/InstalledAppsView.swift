import SwiftUI
import ByStoreDomain

struct InstalledAppsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: InstalledAppsModel
    private let context: InstalledAppsContext?
    private let customization: BundleCustomizationAccess?
    private let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    @State private var customizationSubject: BundleEditorSubject?

    init(context: InstalledAppsContext?, access: InstalledAppsAccess?, decide: InstalledOperationDecision? = nil,
         customization: BundleCustomizationAccess? = nil,
         scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?) {
        self.context = context
        self.customization = customization
        self.scene = scene
        _model = StateObject(wrappedValue: InstalledAppsModel(access: access, decide: decide, scene: scene))
    }

    var body: some View {
        List {
            if context == model.context {
                inventoryStatus
                if let slot = model.selectedSlot {
                    InstalledSlotDetail(slot: slot, model: model, operations: model.operations)
                    if customization != nil, let subject = subject(for: slot) {
                        Button("Bundle Customization") { customizationSubject = subject }
                    }
                    Button("Back to Installed Apps") { model.closeDetail() }
                } else {
                    InstalledSlotList(model: model, operations: model.operations)
                }
                if let review = model.review {
                    InstalledOperationReview(review: review, model: model, operations: model.operations)
                }
                InstalledOperationList(model: model.operations)
            } else {
                ProgressView("Opening installed apps")
            }
        }
        .navigationTitle(model.selectedSlot == nil ? "Installed Apps" : "App Details")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("installed-apps")
        .task(id: context) { if scenePhase == .active { model.appear(context) } }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.appear(context) }
            else { model.disappear() }
        }
        .onDisappear { model.disappear() }
        .sheet(item: $customizationSubject) { subject in
            if let customization {
                NavigationView {
                    BundleCustomizationView(subject: subject, access: customization) {
                        guard let slot = model.selectedSlot, self.subject(for: slot) == subject else { return nil }
                        return scene()
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { customizationSubject = nil }
                        }
                    }
                }
                .navigationViewStyle(.stack)
            }
        }
    }

    private func subject(for slot: InstalledSlot) -> BundleEditorSubject? {
        guard model.status == .ready, let context, model.context == context, slot.hasCurrentRecord,
              !model.operations.blocks([slot]), let record = slot.record,
              record.manifestID != nil, record.artifactID != nil else { return nil }
        return try? BundleEditorSubject(
            scope: SettingScope(identity: record.scope), configurationRevision: context.configurationRevision,
            generations: context.generations, installed: record
        )
    }

    @ViewBuilder
    private var inventoryStatus: some View {
        Section {
            switch model.status {
            case .inactive: EmptyView()
            case .loading: ProgressView("Reading installed slots")
            case .ready: EmptyView()
            case .unavailable(let issue): Text(issue.message)
            }
            if model.status != .ready, model.inventory != nil {
                Text("Previous installed inventory").foregroundColor(.secondary)
            }
            if model.status != .loading {
                Button("Reload Installed Apps") { model.reload() }
            }
            if model.isPreparing { ProgressView("Preparing owner plan") }
            if let issue = model.actionIssue { Text(issue.message) }
        }
    }
}

private struct InstalledSlotList: View {
    @ObservedObject var model: InstalledAppsModel
    @ObservedObject var operations: InstalledOperationsModel

    var body: some View {
        let updates = model.slots.filter { $0.update != nil }
        if !updates.isEmpty {
            Section("Updates") {
                ForEach(updates) { slot in
                    Button { model.select(slot) } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: slot.name.value)
                            if let offer = slot.update {
                                Text(verbatim: offer.release.key.version.rawValue).foregroundColor(.secondary)
                            }
                        }
                    }
                    .accessibilityHint("Shows this slot and its reviewed release.")
                }
            }
        }
        Section("Installed slots") {
            if model.slots.isEmpty, model.status == .ready {
                Text("No tracked slots on this device.")
            }
            ForEach(model.slots) { slot in
                Button { model.select(slot) } label: {
                    VStack(alignment: .leading) {
                        Text(verbatim: slot.name.value).font(.headline)
                        Text(verbatim: slot.id.effectiveBundleID.rawValue).font(.caption).foregroundColor(.secondary)
                        Text(slot.displayPresence).font(.subheadline)
                    }
                }
                .accessibilityHint("Shows the installed slot and its available actions.")
            }
            if !model.batchSlots.isEmpty {
                Button("Review Profile Renewal for Eligible Apps") { model.prepareBatch() }
                    .disabled(!model.canPrepareBatch)
            }
        }
    }
}

private struct InstalledSlotDetail: View {
    let slot: InstalledSlot
    @ObservedObject var model: InstalledAppsModel
    @ObservedObject var operations: InstalledOperationsModel

    var body: some View {
        Section {
            Text(verbatim: slot.name.value).font(.headline).accessibilityAddTraits(.isHeader)
            Text(slot.displayPresence)
            InstalledTextRow("Installed bundle", slot.id.effectiveBundleID.rawValue)
            if let record = slot.record {
                InstalledTextRow("Original bundle", record.originalMainBundleID.rawValue)
                InstalledTextRow("Version", record.version)
                if let build = record.build { InstalledTextRow("Build", build) }
                if let expiry = record.expiresAt { InstalledTextRow("App expiry", expiry.formatted()) }
                if let refresh = record.lastRefreshAt { InstalledTextRow("Last profile refresh", refresh.formatted()) }
                if record.signer == nil { Text("Installed signer unavailable").foregroundColor(.secondary) }
                ForEach(record.extensions, id: \.effectiveBundleID) { item in
                    InstalledTextRow("Extension", item.effectiveBundleID.rawValue)
                }
            }
        }
        if !slot.targets.isEmpty {
            Section("Profile expiry by target") {
                ForEach(slot.targets, id: \.bundle) { target in
                    InstalledTextRow(target.bundle.rawValue, target.expiresAt?.formatted() ?? "Expiry unavailable")
                }
            }
        }
        if let offer = slot.update {
            Section("Eligible update") {
                InstalledTextRow("Release", offer.release.key.version.rawValue)
                if let build = offer.release.key.build { InstalledTextRow("Build", build.rawValue) }
                InstalledTextRow("Track", offer.release.key.trackID.rawValue)
                if let minimum = offer.release.operatingSystems.minimum {
                    InstalledTextRow("Minimum OS", minimum.description)
                }
                if let maximum = offer.release.operatingSystems.maximum {
                    InstalledTextRow("Maximum OS", maximum.description)
                }
                permissionChanges(offer.permissionChanges)
            }
        }
        Section("App actions") {
            ForEach(InstalledAction.allCases) { action in
                if let eligibility = slot.offers[action] {
                    Button(action.title, role: action == .remove ? .destructive : nil) { model.prepare(action, for: slot) }
                        .disabled(!model.canPrepare(action, slot: slot))
                    if case .blocked(let reason) = eligibility { Text(reason.message).foregroundColor(.secondary) }
                }
            }
            if operations.blocks([slot]) {
                Text("Review the earlier operation before changing this slot.").foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func permissionChanges(_ changes: [InstalledPermissionChange]?) -> some View {
        if let changes {
            if changes.allSatisfy({ $0.added.isEmpty && $0.removed.isEmpty }) {
                Text("The owner reported no permission changes.")
            }
            ForEach(changes, id: \.bundle) { change in
                if !change.added.isEmpty || !change.removed.isEmpty {
                    Text(verbatim: change.bundle.rawValue).font(.subheadline)
                    ForEach(change.added, id: \.self) { InstalledTextRow("Added", $0.value) }
                    ForEach(change.removed, id: \.self) { InstalledTextRow("Removed", $0.value) }
                }
            }
        } else {
            Text("Permission changes are unavailable. Review the owner’s plan before continuing.")
                .foregroundColor(.secondary)
        }
    }
}

private struct InstalledOperationReview: View {
    let review: InstalledActionReview
    @ObservedObject var model: InstalledAppsModel
    @ObservedObject var operations: InstalledOperationsModel

    var body: some View {
        Section("Review \(review.action.title)") {
            ForEach(review.slots) { slot in
                InstalledTextRow(slot.name.value, slot.id.effectiveBundleID.rawValue)
            }
            if let release = review.slots.first?.update?.release, review.action == .update {
                InstalledTextRow("Selected release", release.key.version.rawValue)
            }
            DecisionOriginButton("Confirm with Operation Owner") { model.submit(review) }
                .disabled(!model.canSubmit(review))
            Button("Close Review") { model.closeReview() }
        }
    }
}

struct InstalledOperationList: View {
    @ObservedObject var model: InstalledOperationsModel

    var body: some View {
        if !model.rows.isEmpty {
            Section("Operations") {
                ForEach(model.rows) { row in
                    InstalledOperationProgress(row: row, model: model)
                }
            }
        }
    }
}

private struct InstalledOperationProgress: View {
    let row: InstalledOperationPresentation
    @ObservedObject var model: InstalledOperationsModel

    var body: some View {
        DisclosureGroup(row.status.title) {
            Text(operationTitle).font(.headline)
            if let snapshot = row.snapshot {
                if let phase = snapshot.phase { InstalledTextRow("Phase", phase.title) }
                if row.status == .running || row.status == .cancellationRequested {
                    if let progress = snapshot.progress.fractionCompleted {
                        ProgressView(value: progress, total: 1) { Text("Operation progress") }
                    } else { ProgressView("Waiting for owner progress") }
                }
            }
            if let result = row.result {
                ForEach(result.applications, id: \.key) { application in
                    InstalledTextRow(row.names[application.key]?.value ?? application.key.effectiveBundleID.rawValue,
                        application.presence.title)
                }
            }
            if let issue = row.observationIssue { Text(issue.message).foregroundColor(.secondary) }
            if let issue = row.commandIssue { Text(issue.message) }
            if row.cancellation == .awaitingUninterruptibleCall {
                Text("Waiting for the in-flight device call to finish.")
            }
            if row.canCancel {
                DecisionOriginButton("Request Cancellation", role: .destructive) { model.cancel(row.id) }
                    .disabled(model.working.contains(row.id))
            }
            Button("Read Operation State") { model.observe(row.id) }
            if row.canReadRecovery {
                Button("Review Recovery") { model.proposeRecovery(row.id) }
                    .disabled(model.working.contains(row.id))
            }
            if let recovery = row.recovery {
                let disclosure = InstalledOperationDisclosure(purpose: .recovery(recovery.action))
                ForEach(disclosure.details, id: \.self) { Text($0) }
                if recovery.action != .requireUserAction {
                    Button(disclosure.title) { model.recover(row.id, proposal: recovery) }
                        .disabled(!model.canRecover(row.id))
                }
            }
        }
        .accessibilityHint("Shows the committed operation state and available recovery.")
        .accessibilityIdentifier("installed-operation")
    }

    private var operationTitle: String {
        switch row.reference.plan.command.operationKind {
        case .update, .selfUpdate: "App update"
        case .profileRefresh: "Profile renewal"
        case .fullResign: "Full resign"
        case .remove: "Device removal"
        case .reinstall: "App reinstall"
        default: "App installation"
        }
    }
}

private struct InstalledTextRow: View {
    let title: String
    let value: String
    init(_ title: String, _ value: String) { self.title = title; self.value = value }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(.caption).foregroundColor(.secondary)
            Text(verbatim: value)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension InstalledSlot {
    var displayPresence: String {
        if hasCurrentRecord {
            switch state.currentRecord?.activity {
            case .active: return "Active"
            case .inactive: return "Inactive"
            default: break
            }
        }
        return state.presence.title
    }
}

private extension InstalledApplicationPresence {
    var title: String {
        switch self {
        case .present: "Present on device"
        case .absent: "Absent on device"
        case .partial: "Partial device readback"
        case .unknown: "Device presence unverified"
        }
    }
}

private extension OperationPhase {
    var title: String {
        switch self {
        case .acquired: "Acquiring input"
        case .inspected: "Inspecting app"
        case .customized: "Applying customization"
        case .identityResolved: "Verifying signer"
        case .profilesPrepared: "Preparing profiles"
        case .signed: "Signing"
        case .verified: "Verifying app"
        case .packaged: "Packaging"
        case .transferring: "Transferring to device"
        case .submitted: "Submitted to device"
        case .observing: "Reading device outcome"
        case .committing: "Recording outcome"
        case .cleaning: "Releasing resources"
        case .backup: "Backing up"
        case .jit: "Preparing runtime"
        }
    }
}
