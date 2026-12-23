import SwiftUI
import ByStoreDomain

struct OnboardingSceneContent<Root: View>: View {
    @ObservedObject var model: OnboardingPagesAndReplay
    @ViewBuilder var root: () -> Root

    var body: some View {
        if let page = model.page {
            OnboardingPageView(model: model, page: page)
        } else {
            root()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if model.saved != nil || model.problem != nil {
                        OnboardingOptions(model: model)
                    }
                }
        }
    }
}

private struct OnboardingPageView: View {
    @ObservedObject var model: OnboardingPagesAndReplay
    let page: OnboardingPage
    @AccessibilityFocusState private var focusedHeading: OnboardingStep?

    private var primaryTitle: LocalizedStringKey {
        if page.step == .completion { return page.mode == .replay ? "Done" : "Finish onboarding" }
        return "Continue"
    }

    private var primaryEnabled: Bool {
        if page.step == .completion { return page.mode == .replay || model.canChangeCompletion }
        return page.mode == .replay || page.step == .welcome || model.isObserved(page.step)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                let position = (OnboardingStep.allCases.firstIndex(of: page.step) ?? 0) + 1
                Text("Step \(position) of \(OnboardingStep.allCases.count)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .accessibilityIdentifier("onboarding.progress")

                Text(title)
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("onboarding.heading")
                    .accessibilityFocused($focusedHeading, equals: page.step)

                Text(instructions)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding.instructions")

                if OnboardingPagesAndReplay.prerequisites.contains(page.step) {
                    prerequisiteStatus(page.step)
                    if page.mode == .initial {
                        let actions = OnboardingOwnerAction.allCases.filter { $0.step == page.step && model.canPresent($0) }
                        ForEach(actions, id: \.self) { action in
                            Button(action.label) { ifCurrent { model.present(action) } }
                                .buttonStyle(.bordered)
                        }
                    }
                }

                if page.step == .completion {
                    ForEach(OnboardingPagesAndReplay.prerequisites, id: \.self) { step in
                        prerequisiteStatus(step)
                    }
                }

                OnboardingProblemView(model: model)
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .id(page.step)
        .accessibilityIdentifier("onboarding.scroll")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Button {
                    ifCurrent {
                        if page.step == .completion { model.finish() } else { model.continuePage() }
                    }
                } label: {
                    Text(primaryTitle)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!primaryEnabled)
                .accessibilityIdentifier("onboarding.primary")

                if page.mode == .initial, OnboardingPagesAndReplay.prerequisites.contains(page.step),
                   !model.isObserved(page.step) {
                    Button { ifCurrent { model.setUpLater() } } label: {
                        Text("Set Up Later").frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("onboarding.later")
                }

                HStack {
                    if page.step != .welcome {
                        Button { ifCurrent { model.back() } } label: {
                            Text("Back").frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("onboarding.back")
                    }
                    Spacer()
                    Button { ifCurrent { model.close() } } label: {
                        Text(page.mode == .initial ? "Finish later" : "Close replay")
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("onboarding.close")
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
            .disabled(!model.canInteract || model.isBusy)
        }
        .onAppear { focusedHeading = page.step }
        .onChange(of: page.step) { step in focusedHeading = step }
    }

    private func ifCurrent(_ action: () -> Void) {
        if model.page == page { action() }
    }

    private var title: LocalizedStringKey {
        switch page.step {
        case .welcome: "Welcome to byStore"
        case .pairing: "Pair your device"
        case .externalVPN: "Connect the VPN"
        case .account: "Apple Account"
        case .completion:
            OnboardingPagesAndReplay.prerequisites.allSatisfy(model.isObserved) ? "Onboarding summary" : "Setup incomplete"
        }
    }

    private var instructions: LocalizedStringKey {
        switch page.step {
        case .welcome:
            "Walk through device pairing, VPN access, and your Apple Account. You can finish each part later."
        case .pairing:
            "A trusted pairing record lets byStore talk to your device. Use a record from your own device and keep it private."
        case .externalVPN:
            "Connect through the external VPN app, then verify access to your device. Returning from the VPN app does not verify connectivity."
        case .account:
            "Your Apple Account is used for signing and provisioning. You can sign in later from account settings."
        case .completion:
            page.mode == .replay
                ? "You can review these steps anytime from Onboarding options."
                : "Finishing these pages saves your onboarding progress. App installation and refresh still depend on verified device, VPN, and account access."
        }
    }

    private func prerequisiteStatus(_ step: OnboardingStep) -> some View {
        let name: String
        switch step {
        case .pairing: name = String(localized: "Device pairing")
        case .externalVPN: name = String(localized: "VPN access")
        case .account: name = String(localized: "Apple Account")
        case .welcome, .completion: name = ""
        }
        let observed = model.isObserved(step)
        let status: LocalizedStringKey = observed ? "\(name): confirmed" : "\(name): pending"
        return Label(status,
                     systemImage: observed ? "checkmark.circle" : "clock")
            .accessibilityIdentifier("onboarding.status." + step.rawValue)
    }
}

private struct OnboardingOptions: View {
    @ObservedObject var model: OnboardingPagesAndReplay
    @State private var showsOptions = false
    @State private var confirmsReset = false
    @State private var resetCandidate: OnboardingResetConfirmation?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            OnboardingProblemView(model: model)
            Button {
                showsOptions.toggle()
            } label: {
                HStack {
                    Text("Onboarding options")
                    Spacer()
                    Image(systemName: showsOptions ? "chevron.up" : "chevron.down")
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityValue(showsOptions ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("onboarding.options")

            if showsOptions {
                VStack(alignment: .leading, spacing: 12) {
                    if model.saved?.isComplete == false {
                        Button("Resume setup") { model.resumeInitialSetup() }
                            .accessibilityIdentifier("onboarding.resume")
                    }
                    Button("Replay onboarding") { model.openReplay() }
                        .disabled(model.saved == nil)
                        .accessibilityIdentifier("onboarding.replay")
                    if model.saved?.isComplete == true {
                        Button("Reset onboarding completion") {
                            resetCandidate = model.proposeReset()
                            confirmsReset = resetCandidate != nil
                        }
                            .disabled(!model.canChangeCompletion)
                            .accessibilityIdentifier("onboarding.reset")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12)
                .disabled(!model.canInteract || model.isBusy)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .alert("Reset onboarding completion?", isPresented: $confirmsReset, presenting: resetCandidate) { candidate in
            Button("Reset completion", role: .destructive) { model.resetCompletion(candidate) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Show onboarding again next time. Your device, VPN, and account setup stays saved.")
        }
        .onChange(of: model.canInteract) { active in
            if !active { confirmsReset = false; resetCandidate = nil }
        }
    }
}

private struct OnboardingProblemView: View {
    @ObservedObject var model: OnboardingPagesAndReplay

    var body: some View {
        if let problem = model.problem {
            VStack(alignment: .leading, spacing: 8) {
                Text(message(for: problem))
                    .accessibilityIdentifier("onboarding.problem")
                Button("Check saved completion") { model.refresh() }
                    .disabled(model.isBusy || !model.canInteract)
                    .accessibilityIdentifier("onboarding.reconcile")
            }
        } else if model.isBusy {
            ProgressView("Checking onboarding")
                .accessibilityIdentifier("onboarding.working")
        }
    }

    private func message(for code: FailureCode) -> LocalizedStringKey {
        switch code {
        case .unknownOutcome, .partialEffect, .deadlineExceeded:
            "byStore could not confirm what was saved. Check saved completion before trying again."
        case .staleGeneration:
            "Onboarding changed. Check saved completion to refresh this view."
        default:
            "Onboarding progress is temporarily unavailable."
        }
    }
}
