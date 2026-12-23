import ByStoreDomain
import ByStoreWorkflows
import SwiftUI

typealias AppearanceConfigurationLoader = @Sendable () async throws -> AppearanceThemeConfiguration

extension AppearanceThemeProjection {
    func controlTint(in scheme: ColorScheme, contrast: ColorSchemeContrast,
                     style: AppearanceControlContrast.Style = .mixed) -> Color? {
        guard let tint = current?.tint,
              AppearanceControlContrast.canTintControls(tint.value, scheme: scheme, contrast: contrast, style: style) else {
            return nil
        }
        return Color(appearanceHex: tint.value)
    }
}

enum AppearanceControlContrast {
    enum Style { case mixed, bordered }

    static func canTintControls(_ hex: String, scheme: ColorScheme, contrast: ColorSchemeContrast,
                                style: Style = .mixed) -> Bool {
        guard contrast == .standard, hex.count == 6 || (hex.count == 8 && hex.suffix(2).uppercased() == "FF"),
              let rgb = UInt32(hex.prefix(6), radix: 16) else { return false }
        let tint = luminance(red: Int(rgb >> 16), green: Int((rgb >> 8) & 255), blue: Int(rgb & 255))
        // Check window and grouped surfaces, plus white labels on prominent native buttons.
        let surfaces = scheme == .dark ? [0, 28] : [255, 242]
        switch style {
        case .mixed:
            return ratio(tint, 1) >= 4.5 && surfaces.allSatisfy {
                ratio(tint, luminance(red: $0, green: $0, blue: $0)) >= 4.5
            }
        case .bordered:
            // Leave room for the native style's subtle tint behind its label.
            return surfaces.allSatisfy { ratio(tint, luminance(red: $0, green: $0, blue: $0)) >= 6 }
        }
    }

    private static func ratio(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private static func luminance(red: Int, green: Int, blue: Int) -> Double {
        func linear(_ component: Int) -> Double {
            let value = Double(component) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

private extension Color {
    init?(appearanceHex hex: String) {
        guard let rgb = UInt32(hex.prefix(6), radix: 16),
              hex.count == 6 || hex.count == 8 else { return nil }
        let alpha = hex.count == 8 ? UInt32(hex.suffix(2), radix: 16) : 255
        guard let alpha else { return nil }
        self.init(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255, opacity: Double(alpha) / 255)
    }
}

@MainActor
struct AppearanceSettingsView: View {
    private struct Preset: Identifiable {
        let name: LocalizedStringKey
        let hex: String
        var id: String { hex }
    }

    private static let presets = [
        Preset(name: "Teal", hex: "19D3B5"), Preset(name: "Violet", hex: "8B5CF6"),
        Preset(name: "Crimson", hex: "EF4444"), Preset(name: "Blue", hex: "3B82F6"),
        Preset(name: "Gold", hex: "F59E0B"), Preset(name: "Mint", hex: "10B981"),
        Preset(name: "Pink", hex: "EC4899"),
    ]

    let icons: AppearanceIconController?
    let loadConfiguration: AppearanceConfigurationLoader
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    let decide: @MainActor @Sendable (DecisionRequest, IdentityDecisionScene, IdentityDecisionValidity) async throws -> DecisionAnswer

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var theme: AppearanceTheme?
    @State private var draft = ""
    @State private var themeStatus: String?
    @State private var saveTask: Task<Void, Never>?
    @State private var validity: IdentityDecisionValidity?
    @State private var needsThemeReadback = false
    @State private var presentation = UUID()

    var body: some View {
        Form {
            Section("Tint") {
                Picker("Preset", selection: $draft) {
                    if !Self.presets.contains(where: { $0.hex == draft }) {
                        Text(draft.isEmpty ? "Original" : "Custom").tag(draft)
                    }
                    ForEach(Self.presets) { preset in
                        Text(preset.name).tag(preset.hex)
                    }
                }
                TextField("RGB or RGBA hex", text: $draft)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("appearance-theme-hex")
                if draft.isEmpty || editedTint != nil {
                    ThemeColorPreview(color: editedTint.flatMap { Color(appearanceHex: $0.value) }
                                      ?? Color(M01Settings.defaultThemeAssetName))
                    if let editedTint,
                       !AppearanceControlContrast.canTintControls(editedTint.value, scheme: colorScheme, contrast: contrast) {
                        Text("Controls use the system tint for readability.")
                            .foregroundStyle(.secondary)
                    }
                }
                DecisionOriginButton("Save Tint") {
                    if let tint = editedTint { save(tint) }
                }
                .disabled(theme == nil || saveTask != nil || needsThemeReadback || editedTint == nil
                          || editedTint == theme?.tint || scene() == nil)
                .accessibilityIdentifier("appearance-save-tint")
                DecisionOriginButton("Restore Original Tint") { save(nil) }
                    .disabled(theme?.tint == nil || saveTask != nil || needsThemeReadback || scene() == nil)
                if let themeStatus {
                    Text(themeStatus).foregroundStyle(.secondary)
                    if needsThemeReadback || theme == nil {
                        Button("Reload Tint", action: reloadTheme)
                            .disabled(saveTask != nil)
                    }
                }
            }
            if let icons {
                AlternateAppIconPicker(icons: icons, scene: scene)
            }
        }
        .navigationTitle("Appearance")
        .task {
            await loadTheme(for: presentation)
        }
        .onDisappear {
            presentation = UUID()
            validity?.invalidate()
            saveTask?.cancel()
            saveTask = nil
        }
    }

    private var editedTint: M01ThemeHex? { try? M01ThemeHex(draft) }

    private func loadTheme(for origin: UUID) async {
        do {
            let current = try await loadConfiguration().reload()
            guard !Task.isCancelled, presentation == origin else { return }
            theme = current
            draft = current.tint?.value ?? ""
            themeStatus = nil
            needsThemeReadback = false
        } catch {
            guard !Task.isCancelled, presentation == origin else { return }
            themeStatus = message(for: error)
        }
    }

    private func reloadTheme() {
        let origin = presentation
        saveTask = Task {
            await loadTheme(for: origin)
            if presentation == origin { saveTask = nil }
        }
    }

    private func save(_ tint: M01ThemeHex?) {
        guard saveTask == nil, !needsThemeReadback, let theme, let active = scene() else { return }
        let origin = presentation
        let validity = IdentityDecisionValidity()
        self.validity = validity
        themeStatus = nil
        saveTask = Task {
            defer {
                if presentation == origin { saveTask = nil; self.validity = nil }
            }
            do {
                let configuration = try await loadConfiguration()
                let result = try await configuration.save(tint, expected: theme.snapshotID,
                    isCurrent: { presentation == origin && validity.isCurrent && scene() == active },
                    decide: { request in try await decide(request, active, validity) })
                guard presentation == origin, scene() == active, !Task.isCancelled else { return }
                if result.status == .active || result.status == .saved,
                   let current = configuration.projection.current, current.snapshotID == result.savedSnapshot.id {
                    self.theme = current
                    draft = current.tint?.value ?? ""
                } else {
                    needsThemeReadback = true
                    themeStatus = String(localized: "The tint was saved. Reload to verify the current appearance.")
                }
            } catch {
                guard presentation == origin, scene() == active, !Task.isCancelled else { return }
                let failure = error as? Failure
                needsThemeReadback = failure?.code == .staleGeneration || failure?.effectCertainty == .unknown
                    || failure?.effectCertainty == .partial
                themeStatus = message(for: error)
            }
        }
    }

    private func message(for error: any Error) -> String {
        switch (error as? Failure)?.code {
        case .invalidInput: String(localized: "Enter a six-digit RGB or eight-digit RGBA color.")
        case .userRejected, .cancelled: String(localized: "The change was cancelled.")
        case .deadlineExceeded: String(localized: "The request expired. Check the current selection before trying again.")
        case .staleGeneration: String(localized: "The saved appearance changed. Reload and review it.")
        case .partialEffect, .unknownOutcome: String(localized: "The change needs verification.")
        default: String(localized: "The appearance change could not be completed.")
        }
    }
}

private struct ThemeColorPreview: View {
    let color: Color

    var body: some View {
        HStack {
            Text("Preview")
            Spacer()
            RoundedRectangle(cornerRadius: 6).fill(color)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary))
                .frame(width: 44, height: 28)
                .accessibilityHidden(true)
        }
    }
}
