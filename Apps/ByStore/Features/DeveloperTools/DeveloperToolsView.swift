import ByStoreDomain
import SwiftUI
import UIKit

struct DeveloperToolsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: DeveloperToolsModel
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            List {
                if let selection = model.selection {
                    execution(selection)
                    if let review = model.review { prerequisites(review) }
                    imageInspection
                    if model.mode == .server { serverDiagnostics }
                    if model.hasNotifications { alerts }
                } else {
                    Section { Text("Select an installed app on the current device.") }
                }
                if let outcome = model.currentOutcome { result(outcome) }
                if let issue = model.issue {
                    Section { Text(issue.message).accessibilityIdentifier("developer-tools-issue") }
                }
            }
        }
        .navigationTitle("Developer Tools")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("developer-tools")
        .onAppear { if scenePhase == .active { model.appear(scene: scene) } }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.appear(scene: scene) }
            else { model.disappear() }
        }
        .onDisappear { model.disappear() }
    }

    private func execution(_ selection: DeveloperToolSelection) -> some View {
        Section("JIT") {
            Text(verbatim: selection.application.key.effectiveBundleID.rawValue).privacySensitive()
            if let process = selection.process {
                Text("Running process \(process.processID)").privacySensitive()
            } else {
                Text("Open the selected app on the device to check its running process.")
            }
            Picker("Connection", selection: Binding(get: { model.mode }, set: { model.select($0) })) {
                ForEach(DeveloperToolMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.segmented)
            .disabled(model.isBusy || model.blocksNewAttempt)
            if model.mode == .server, selection.server == nil {
                Text("No server is configured for this scope.").foregroundColor(.secondary)
            }
            Button("Check Prerequisites") { model.prepare() }.disabled(!model.canPrepare)
        }
    }

    private func prerequisites(_ review: DeveloperPrerequisites) -> some View {
        Section("Prerequisites") {
            ForEach(review.facts, id: \.kind) { fact in
                let status = model.isCurrent(fact) ? fact.state : .unknown
                VStack(alignment: .leading) {
                    Text(title(fact.kind))
                    Text(detail(fact.kind, state: status)).font(.footnote).foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if case .qualified = review.capability.status, model.isCurrent(review.capability) {
                Text("Owner capability qualified")
            } else {
                Text("This capability is unavailable or still needs qualification.")
            }
            DecisionOriginButton("Review and Request JIT") { model.submit(review) }.disabled(!model.canSubmit)
            Button("Close Review") { model.closeReview() }
        }
    }

    private func title(_ kind: DeveloperPrerequisiteKind) -> String {
        switch kind {
        case .deviceUnlocked: "Device unlocked"
        case .developerModeEnabled: "Developer Mode"
        case .applicationRunning: "Selected process"
        case .compatibleDeveloperImage: "Compatible developer image"
        case .trustcacheAvailable: "Trust cache"
        case .manifestAvailable: "Image manifest"
        case .requiredService: "Required developer service"
        }
    }

    private func detail(_ kind: DeveloperPrerequisiteKind, state: DeveloperPrerequisiteState) -> String {
        switch state {
        case .satisfied: return "Verified"
        case .unknown: return "Current evidence is unavailable."
        case .notSatisfied: break
        }
        switch kind {
        case .deviceUnlocked: return "Unlock the selected device and check again."
        case .developerModeEnabled: return "Review Developer Mode on this device."
        case .applicationRunning: return "Open the selected app and verify its current process."
        case .compatibleDeveloperImage: return "Check the image for this OS build and review owner diagnostics."
        case .trustcacheAvailable, .manifestAvailable: return "Ask the image owner to verify the required components."
        case .requiredService: return "Review the authorized route and service in Device Setup."
        }
    }

    private var imageInspection: some View {
        Section("Developer Image") {
            if let image = model.currentImage {
                Text("Verified image plan")
                Text(verbatim: "\(image.operatingSystemBuild) · \(image.architecture.value)").foregroundColor(.secondary)
                Text("The mount state is checked separately in prerequisites.").font(.footnote)
            }
            if model.hasImageInspection {
                Button("Check Image Plan") { model.inspectImage() }.disabled(model.isBusy)
            } else {
                Text("Image inspection is unavailable.")
            }
        }
    }

    private var serverDiagnostics: some View {
        Section("Server Diagnostics") {
            if let report = model.currentDiagnostic {
                Text(verbatim: report.summary).accessibilityIdentifier("developer-tools-server-summary")
                Button("Copy Diagnostic Summary") {
                    if let current = model.currentDiagnostic {
                        UIPasteboard.general.string = current.summary
                    }
                }
            }
            if model.hasServerDiagnostics {
                Button("Read Server Diagnostics") { model.inspectServer() }
                    .disabled(model.isBusy || model.selection?.server == nil)
            } else {
                Text("Server diagnostics are unavailable.")
            }
        }
    }

    private var alerts: some View {
        Section("Alerts") {
            if let allowed = model.currentAlertsAllowed {
                Text(allowed ? "Alert permission observed." : "Alert permission is unavailable.")
            }
            Button("Check Alert Permission") { model.inspectAlerts() }.disabled(model.isBusy)
        }
    }

    private func result(_ outcome: DeveloperToolOutcome) -> some View {
        Section("JIT Outcome") {
            Text(outcome.message).accessibilityIdentifier("developer-tools-outcome")
            if outcome == .waiting {
                if let progress = model.progress { ProgressView(value: progress) }
                else if model.isBusy { ProgressView() }
            }
            Button("Check Original Attempt") { model.inspect() }.disabled(model.isBusy)
            if model.outcome?.blocksSubmission == true {
                Button("Review Owner Recovery") { model.inspectRecovery() }.disabled(model.isBusy)
            }
            switch model.recovery {
            case .reconcileEffects: Text("The owner needs to reconcile the original request.")
            case .requireUserAction: Text("Follow the developer-tools owner’s instructions.")
            case .resumeLocalCheckpoint: Text("The owner found a checkpoint for this attempt.")
            case .startNewAttempt: Text("The owner requires a separately reviewed attempt.")
            case nil: EmptyView()
            }
        }
    }
}
