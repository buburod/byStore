import ByStoreDomain
import Combine
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

enum ApplicationRoute: String, CaseIterable, Sendable {
    case catalog, installedApps = "installed-apps"
    case accounts, identities, portal = "developer-portal"
    case deviceSetup = "device-setup", backups, developerTools = "developer-tools"

    var title: LocalizedStringKey {
        switch self {
        case .catalog: "Browse"
        case .installedApps: "Installed Apps"
        case .accounts: "Apple Accounts"
        case .identities: "Signing identities"
        case .portal: "Developer Portal"
        case .deviceSetup: "Device Setup"
        case .backups: "Backups & Transfer"
        case .developerTools: "Developer Tools"
        }
    }

    var identifier: String { "scene-router-" + rawValue }

    var ownerGuidance: LocalizedStringKey {
        switch self {
        case .catalog: "Browsing requires the catalog service for the current scope."
        case .installedApps: "Installed apps require a verified device and its app-management service."
        case .accounts: "Sign-in requires the account service for this installation."
        case .identities: "Signing identities require the identity service for the current account and team."
        case .portal: "Portal resources require a verified account, team, and portal session."
        case .deviceSetup: "Pairing and connection setup require the device service."
        case .backups: "Backups and transfers require the backup service for the current app and device."
        case .developerTools: "Developer tools require a verified device and a qualified developer service."
        }
    }

    static func canPresentRoutes(from screen: SceneRouterScreen) -> Bool {
        screen == .ready || screen == .empty || screen == .unavailable || screen == .recoveryBlocked
    }

    func canPresentOwner(from screen: SceneRouterScreen) -> Bool {
        screen == .ready || screen == .empty || (self == .deviceSetup && screen == .unavailable)
    }
}

struct UnavailableApplicationRoute: View {
    let route: ApplicationRoute

    var body: some View {
        Form {
            VStack(alignment: .leading, spacing: 8) {
                Label("Unavailable", systemImage: "info.circle")
                    .accessibilityAddTraits(.isHeader)
                Text(route.ownerGuidance)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(route.identifier + "-unavailable")
        }
        .navigationTitle(route.title)
    }
}

enum PresentationFormatting {
    static func selectedItems(_ count: Int, locale: Locale, bundle: Bundle = .main) -> String {
        String(localized: "\(count) items selected", bundle: bundle, locale: locale,
               comment: "Number of files or folders selected in protected storage.")
    }

    static func resources(_ count: Int, locale: Locale, bundle: Bundle = .main) -> String {
        String(localized: "\(count) resources", bundle: bundle, locale: locale,
               comment: "Number of resources in this inspected bundle component.")
    }

    static func bundleComponents(_ count: Int, locale: Locale, bundle: Bundle = .main) -> String {
        String(localized: "\(count) bundle components", bundle: bundle, locale: locale,
               comment: "Number of application or extension components in the inspected bundle.")
    }

    static func bytes(_ count: UInt64, locale: Locale) -> String {
        count.formatted(.number.locale(locale))
    }

    static func time(_ date: Date, locale: Locale, timeZone: TimeZone = .current) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
    }
}

/// Focus return is presentation metadata on exactly one request. It grants no decision authority.
@MainActor
final class SceneDecisionFocus: ObservableObject {
    @TaskLocal nonisolated static var origin: UUID?
    let requests = PassthroughSubject<UUID, Never>()
    private var mountedControls: Set<UUID> = []
    private(set) var restoredControl: UUID?

    func register(_ id: UUID) { mountedControls.insert(id) }
    func retire(_ id: UUID) { mountedControls.remove(id) }

    @discardableResult
    func restore(_ id: UUID?) -> Bool {
        guard let id, mountedControls.contains(id) else {
            restoredControl = nil
            return false
        }
        restoredControl = id
        requests.send(id)
        return true
    }

    func clear() { restoredControl = nil }
}

private struct SceneDecisionFocusKey: EnvironmentKey {
    static let defaultValue: SceneDecisionFocus? = nil
}

extension EnvironmentValues {
    var sceneDecisionFocus: SceneDecisionFocus? {
        get { self[SceneDecisionFocusKey.self] }
        set { self[SceneDecisionFocusKey.self] = newValue }
    }
}

struct DecisionOriginButton<Label: View>: View {
    @Environment(\.sceneDecisionFocus) private var focus
    @Environment(\.isEnabled) private var isEnabled
    @AccessibilityFocusState private var focused: Bool
    @State private var id = UUID()
    let role: ButtonRole?
    let action: () -> Void
    let label: () -> Label

    init(role: ButtonRole? = nil, action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Label) {
        self.role = role
        self.action = action
        self.label = label
    }

    var body: some View {
        let button = Button(role: role, action: {
            if let focus {
                focus.clear()
                SceneDecisionFocus.$origin.withValue(id, operation: action)
            } else {
                action()
            }
        }, label: label)
        if let focus {
            button
                .accessibilityFocused($focused)
                .onAppear { focus.register(id) }
                .onDisappear { focus.retire(id) }
                .onReceive(focus.requests) { target in
                    if target == id && isEnabled { focused = true }
                }
                .onChange(of: isEnabled) { enabled in
                    if enabled && focus.restoredControl == id { focused = true }
                }
        } else {
            button
        }
    }
}

extension DecisionOriginButton where Label == Text {
    init(_ title: LocalizedStringKey, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.init(role: role, action: action) { Text(title) }
    }
}

enum PresentationAccessibility {
    static func applyMotionPreference(_ reduceMotion: Bool, to transaction: inout Transaction) {
        if reduceMotion {
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

#if os(iOS)
/// The presented sheet owns its hardware keyboard commands until it leaves the window.
struct PresentationKeyboardDismissal: UIViewRepresentable {
    let dismiss: () -> Void

    func makeUIView(context: Context) -> Responder {
        let responder = Responder(frame: .zero)
        responder.dismissPresentation = dismiss
        return responder
    }

    func updateUIView(_ responder: Responder, context: Context) {
        responder.dismissPresentation = dismiss
    }

    static func dismantleUIView(_ responder: Responder, coordinator: ()) {
        responder.dismissPresentation = nil
        responder.resignFirstResponder()
    }

    final class Responder: UIView {
        var dismissPresentation: (() -> Void)?

        override var canBecomeFirstResponder: Bool { true }

        override var keyCommands: [UIKeyCommand]? {
            let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(close))
            escape.wantsPriorityOverSystemBehavior = true
            let closeWindow = UIKeyCommand(input: "w", modifierFlags: .command, action: #selector(close))
            return [escape, closeWindow]
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                resignFirstResponder()
            } else {
                // SwiftUI can attach the view before the sheet has joined the responder chain.
                Task { @MainActor [weak self] in
                    guard let self, self.window != nil, self.dismissPresentation != nil else { return }
                    self.becomeFirstResponder()
                }
            }
        }

        @objc private func close() { dismissPresentation?() }
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
/// Exercises the actual decision presentation without dispatching a workflow.
struct DecisionPresentationRuntimeFixture: View {
    static let launchArgument = "--bst-app-0029-decision"
    private let rightToLeft = ProcessInfo.processInfo.arguments.contains("--bst-app-0029-rtl")
    @State private var presenting = false
    @State private var dismissed = false
    @State private var answer: DecisionChoice?
    @State private var origin: UUID?
    @State private var returnedFocus = false
    @StateObject private var decisionFocus = SceneDecisionFocus()

    private let request = try? DecisionRequest(
        id: DecisionID(UUID()), operationID: OperationID(UUID()), attemptID: AttemptID(UUID()),
        generations: ContextGenerations(),
        deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max)),
        choices: [.approve, .cancelOperation]
    )

    var body: some View {
        Form {
            HStack {
                Text(verbatim: "Start").accessibilityIdentifier("fixture-leading")
                Spacer()
                Text(verbatim: "End").accessibilityIdentifier("fixture-trailing")
            }
            DecisionOriginButton("Review action") {
                origin = SceneDecisionFocus.origin
                presenting = true
            }
                .accessibilityIdentifier("fixture-open-decision")
            if dismissed {
                Text(verbatim: "Dismissed").accessibilityIdentifier("fixture-dismissed")
            }
            if returnedFocus {
                Text(verbatim: "Focus returned").accessibilityIdentifier("fixture-focus-returned")
            }
            if let answer {
                Text(verbatim: answer.rawValue).accessibilityIdentifier("fixture-answered")
            }
        }
        .environment(\.sceneDecisionFocus, decisionFocus)
        .sheet(isPresented: $presenting, onDismiss: { returnedFocus = decisionFocus.restore(origin) }) {
            if let request {
                SceneDecisionView(
                    request: request, providerDisclosure: nil, identityDisclosure: nil,
                    catalogDisclosure: nil, installedDisclosure: nil, deepLinkDisclosure: nil,
                    backupDisclosure: nil, developerToolsDisclosure: nil,
                    onAnswer: { answer = $0; presenting = false },
                    onDismiss: { dismissed = true; presenting = false }
                )
            }
        }
        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
    }
}

/// Read-only simulator fixture. It accepts a typed query without touching any external service.
struct CatalogSearchRuntimeFixture: View {
    static let launchArgument = "--bst-app-0029-catalog-search"

    private let scene = IdentityDecisionScene(sceneID: ScenePresentationID(),
        registration: SceneRegistrationIdentity(generation: 1), activitySequence: 1)

    private let context = try? Self.makeContext()

    var body: some View {
        NavigationView {
            if let context {
                CatalogView(context: context, access: Self.access, scene: { [scene] in scene })
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private static func makeContext() throws -> CatalogBrowseContext {
        let scope = try Scope(installationID: InstallationID(UUID()))
        return try CatalogBrowseContext(scope: scope, generations: ContextGenerations(),
            configuration: ConfigSnapshotID(scope: scope, schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 1)),
            registryGeneration: SourceGeneration(rawValue: 1), operatingSystem: CatalogOSVersion("15.0"),
            platform: ReleasePlatformID(rawValue: "ios"))
    }

    private static let access = CatalogBrowseAccess(catalog: FixtureCatalog(), read: { request in
        if let text = request.criteria.search?.value, text != "orchard" { throw CatalogScreenIssue.offline }
        return try CatalogBrowseSnapshot(request: request, sources: [], categories: [], applications: [])
    }, downloadIdentity: { _, _ in throw CatalogScreenIssue.unavailable }, clock: FixtureClock(),
        deadline: { MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100)) })

    private struct FixtureClock: MonotonicClock {
        func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 1) }
    }

    private struct FixtureCatalog: CatalogPort {
        func normalize(_ input: URL) throws -> SourceURLIdentity { throw CatalogScreenIssue.unavailable }
        func preview(_ input: SourceInput) async throws -> SourceCandidate { throw CatalogScreenIssue.unavailable }
        func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID { throw CatalogScreenIssue.unavailable }
        func refresh(_ id: SourceID, policy: FetchPolicy) async throws -> CatalogRevision { throw CatalogScreenIssue.unavailable }
        func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] { throw CatalogScreenIssue.unavailable }
        func select(_ release: ReleaseID, target: TargetCompatibility) async throws -> AcquisitionSpec { throw CatalogScreenIssue.unavailable }
        func remove(_ id: SourceID, expectedRevision: UInt64) async throws -> SourceRemovalReceipt { throw CatalogScreenIssue.unavailable }
    }
}
#endif
