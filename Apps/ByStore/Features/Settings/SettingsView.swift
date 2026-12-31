import Dispatch
import SwiftUI
import UIKit
import ByStoreDomain
import ByStoreWorkflows

@MainActor
struct SettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: SettingsPresentation
    @State private var action: Task<Void, Never>?
    private let appearance: (() -> AppearanceSettingsView)?
    private let providers: (() -> ProviderSettingsRouteView)?
    private let deviceSetup: (() -> DeviceSetupView)?
    private let diagnostics: (() -> DiagnosticsView)?
    private let support: SupportFeedbackModel

    init(load: @escaping SettingsConfigurationLoader, scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?,
         decide: @escaping SettingsChangeDecision, appearance: (() -> AppearanceSettingsView)? = nil,
         providers: (() -> ProviderSettingsRouteView)? = nil, deviceSetup: (() -> DeviceSetupView)? = nil,
         diagnostics: (() -> DiagnosticsView)? = nil, support: SupportFeedbackModel) {
        _model = StateObject(wrappedValue: SettingsPresentation(load: load, scene: scene, decide: decide))
        self.appearance = appearance
        self.providers = providers
        self.deviceSetup = deviceSetup
        self.diagnostics = diagnostics
        self.support = support
    }

    var body: some View {
        Form {
            Section("Personalization") {
                if let appearance {
                    NavigationLink(destination: appearance()) {
                        Label("Appearance & App Icon", systemImage: "paintbrush")
                    }
                    .accessibilityIdentifier("settings-appearance")
                } else {
                    unavailable("Appearance & App Icon", reason: "Available after startup.")
                }
            }

            Section("Configuration") {
                if let providers {
                    NavigationLink(destination: providers()) {
                        Label("Anisette & SideSign", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("settings-provider-editors")
                } else {
                    unavailable("Anisette & SideSign", reason: "Requires a verified account and provider configuration.")
                        .accessibilityIdentifier("settings-provider-editors-unavailable")
                }

                if let deviceSetup {
                    NavigationLink(destination: deviceSetup()) {
                        Label("Device & Connection Setup", systemImage: "network")
                    }
                    .accessibilityIdentifier("settings-device-setup")
                } else {
                    unavailable("WireGuard Configuration",
                                reason: "A verified connection owner is required to manage protected network settings.")
                        .accessibilityIdentifier("settings-wireguard-unavailable")
                }
            }

            if let review = model.review { changeReview(review) }
            if let saved = model.saved {
                Section("Developer Options") {
                    ForEach(saved.rows.filter { $0.group == .visibility }, content: preference)
                    if saved.showsDeveloperOptions, !model.needsReadback {
                        DisclosureGroup("Logging") {
                            ForEach(saved.rows.filter { $0.group == .logging }, content: preference)
                            Button("Preview Logging Reset") { perform { await model.preview(.resetLogging) } }
                                .disabled(!model.canEdit)
                                .accessibilityIdentifier("settings-preview-reset")
                        }
                        DisclosureGroup("Per-Operation Logging") {
                            if !saved.operationsLoggingEnabled {
                                Text("Enable verbose operations logging to apply these saved preferences.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(saved.rows.filter { $0.group == .operation }, content: preference)
                        }
                        DisclosureGroup("Experimental Features") {
                            Text("Device and service experiments require approval from their owning workflow.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Show developer options to review advanced logging and experimental availability.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            compatibilitySection(model.saved)

            if model.isBusy || model.status != nil || model.needsReadback {
                Section("Settings Status") {
                    if model.isBusy { ProgressView("Checking settings") }
                    if let status = model.status {
                        Text(status.message).accessibilityIdentifier("settings-status")
                    }
                    if model.needsReadback {
                        Button("Reload Settings") { perform { await model.reload() } }
                            .disabled(model.isBusy)
                            .accessibilityIdentifier("settings-reload")
                    }
                }
            }

            Section("Support") {
                NavigationLink(destination: diagnostics?() ?? DiagnosticsView()) {
                    Label("Diagnostics", systemImage: "stethoscope")
                }
                .accessibilityIdentifier("settings-diagnostics")
                NavigationLink(destination: SupportFeedbackAndLicensesView(model: support)) {
                    Label("Support, Feedback & Licenses", systemImage: "questionmark.circle")
                }
                .accessibilityIdentifier("settings-support")
            }
        }
        .navigationTitle("Settings")
        .accessibilityIdentifier("settings-screen")
        .background {
            DeveloperOptionsSwipe(isEnabled: scenePhase == .active && model.canEdit) {
                perform { await model.previewDeveloperOptionsGesture() }
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await model.reload() }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { suspend() }
        }
        .onDisappear(perform: suspend)
    }

    private func preference(_ row: SettingsPreferenceRow) -> some View {
        Toggle(row.title, isOn: Binding(get: { row.isOn }, set: { value in
            perform { await model.preview(.set(row.id, value)) }
        }))
        .disabled(!model.canEdit)
        .accessibilityIdentifier("settings-preference-\(row.id.rawValue)")
    }

    private func changeReview(_ review: SettingsReview) -> some View {
        Section("Review Changes") {
            ForEach(review.changes) { change in
                VStack(alignment: .leading, spacing: 4) {
                    Text(change.title)
                    Text(change.after ? "Turn on" : "Turn off")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            DecisionOriginButton("Confirm Settings Change") { perform { await model.save(reviewID: review.id) } }
                .disabled(model.isBusy)
                .accessibilityIdentifier("settings-confirm")
            Button("Cancel Review", action: model.discardReview)
                .disabled(model.isBusy)
                .accessibilityIdentifier("settings-cancel-preview")
        }
    }

    private func compatibilitySection(_ saved: SettingsSavedPreferences?) -> some View {
        Section("Compatibility") {
            compatibilityRow("Legacy Anisette Server Menu", id: "SET-011")
            compatibilityRow("Legacy Free-Account App ID Deletion", id: "SET-037")
            if !model.needsReadback, let saved, saved.otherCompatibilityCount > 0 {
                Text("Other legacy entries retained: \(saved.otherCompatibilityCount)")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func compatibilityRow(_ title: LocalizedStringKey, id: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(compatibilityLabel(model.compatibilityStatus(for: id)))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings-compatibility-\(id)")
    }

    private func compatibilityLabel(_ status: SettingsCompatibilityStatus) -> LocalizedStringKey {
        switch status {
        case .notRead: "Compatibility has not been checked."
        case .reading: "Checking saved compatibility entries."
        case .unavailable: "Saved compatibility entries are unavailable."
        case .needsReadback: "Reload saved settings to check compatibility."
        case .unused: "Unused legacy option."
        case .retained: "Retained for compatibility. No effect."
        }
    }

    private func unavailable(_ title: LocalizedStringKey, reason: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(reason).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func perform(_ work: @escaping @MainActor () async -> Void) {
        guard action == nil else { return }
        action = Task {
            await work()
            if !Task.isCancelled { action = nil }
        }
    }

    private func suspend() {
        action?.cancel()
        action = nil
        model.suspend()
    }
}

/// Observes swipes inside the Settings form while leaving its scrolling and accessible toggle intact.
struct DeveloperOptionsSwipe: UIViewRepresentable {
    let isEnabled: Bool
    let review: () -> Void

    func makeUIView(context: Context) -> Surface {
        let surface = Surface(frame: .zero)
        surface.isUserInteractionEnabled = false
        return surface
    }

    func updateUIView(_ surface: Surface, context: Context) {
        surface.updateReview(isEnabled ? review : nil)
    }

    static func dismantleUIView(_ surface: Surface, coordinator: ()) {
        surface.updateReview(nil)
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        private weak var observingWindow: UIWindow?
        private var review: (() -> Void)?
        private var gesture = DiagnosticFeatureVisibility.Gesture()

        private lazy var swipe: UISwipeGestureRecognizer = {
            let recognizer = UISwipeGestureRecognizer(target: self, action: #selector(receiveSwipe))
            recognizer.direction = .up
            recognizer.numberOfTouchesRequired = 3
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfActive()
        }

        func updateReview(_ review: (() -> Void)?) {
            let previousEnabled = self.review != nil
            self.review = review
            if previousEnabled != (review != nil) { attachIfActive() }
        }

        private func attachIfActive() {
            observingWindow?.removeGestureRecognizer(swipe)
            observingWindow = nil
            gesture = .init()
            if review != nil, let window {
                window.addGestureRecognizer(swipe)
                observingWindow = window
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            window?.windowScene?.activationState == .foregroundActive && bounds.contains(touch.location(in: self))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func receiveSwipe() {
            guard window?.windowScene?.activationState == .foregroundActive, let review else { return }
            if gesture.recordSwipe(at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)) {
                review()
            }
        }
    }
}
