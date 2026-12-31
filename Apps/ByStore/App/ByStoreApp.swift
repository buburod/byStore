import SwiftUI
import ByStoreDomain
import ByStoreWorkflows
import ByStoreInfrastructure
import ByStoreWidgetShared

@main
struct ByStoreApp: App {
    private let decisionBroker = SceneDecisionBroker()
    // M08 acquisition and M11 admission are installed by their production composition.
    private let deepLinkInstallation = DeepLinkInstallation()
    // Owner cohorts register with this retained composition for the app's entire lifetime.
    static let recoveryStartup = try? RecoveryStartupComposition.application()
    private static let appearanceTheme = AppearanceThemeProjection()
    private static let appearanceIcons = AppearanceIconController(port: .application())

    private static var appShell: any AppShellPort {
        if let recoveryStartup { return recoveryStartup }
        return UnavailableBootstrapShell()
    }

    var body: some Scene {
        WindowGroup {
#if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains(DecisionPresentationRuntimeFixture.launchArgument) {
                DecisionPresentationRuntimeFixture()
            } else if ProcessInfo.processInfo.arguments.contains(CatalogSearchRuntimeFixture.launchArgument) {
                CatalogSearchRuntimeFixture()
            } else {
                normalScene
            }
#else
            normalScene
#endif
        }
    }

    @ViewBuilder
    private var normalScene: some View {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains(AccountAccessibilityRuntimeFixture.launchArgument) {
            AccountAccessibilityRuntimeFixture()
        } else {
            applicationScene
        }
#else
        applicationScene
#endif
    }

    private func catalogScreen(for startup: RecoveryStartupComposition) -> ScopedCatalogScreen {
        let load: @Sendable () async throws -> CatalogComposition = {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let os = try CatalogOSVersion("\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
            return try await startup.catalogForPresentation(operatingSystem: os)
        }
        let ingress: @Sendable () async throws -> ArtifactIngressComposition = {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let os = try CatalogOSVersion("\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
            return try await startup.artifactIngressForPresentation(operatingSystem: os)
        }
        let broker = decisionBroker
        let decide: CatalogDecisionRequest = { request, disclosure, scene, validity in
            try await broker.requestCatalog(request, disclosure: disclosure, scene: scene, validity: validity)
        }
        return { scene in CatalogRouteView(load: load, loadIngress: ingress, decide: decide, scene: scene) }
    }

    private func providerScreen(for startup: RecoveryStartupComposition) -> ScopedProviderSettingsScreen {
        let broker = decisionBroker
        return { scene in ProviderSettingsRouteView(startup: startup, broker: broker, scene: scene) }
    }

    private func accountScreen(for startup: RecoveryStartupComposition) -> ScopedAccountScreen {
        let broker = decisionBroker
        return { scene in RemoteAccountRouteView(startup: startup, broker: broker, scene: scene) }
    }

    private var applicationScene: some View {
        let theme = Self.appearanceTheme
        let load: AppearanceConfigurationLoader? = Self.recoveryStartup.map { startup in
            { @Sendable in try await startup.appearanceConfiguration(using: theme) }
        }
        let settings: SettingsConfigurationLoader? = Self.recoveryStartup.map { startup in
            { @Sendable in try await startup.settingsConfiguration() }
        }
        let catalog = Self.recoveryStartup.map { catalogScreen(for: $0) }
        let providers = Self.recoveryStartup.map { providerScreen(for: $0) }
        let portal = Self.recoveryStartup.map { startup -> ScopedPortalResourcesScreen in
            { scene in PortalResourcesRouteView(startup: startup, scene: scene) }
        }
        return SceneRouterView(appShell: Self.appShell, decisionBroker: decisionBroker,
                               onboardingCompletion: Self.recoveryStartup, deepLinkInstallation: deepLinkInstallation,
                               makeAccountScreen: Self.recoveryStartup.map { accountScreen(for: $0) },
                               makePortalResourcesScreen: portal, makeCatalogScreen: catalog,
                               appearanceTheme: theme, appearanceIcons: Self.appearanceIcons, loadAppearance: load,
                               loadSettings: settings, makeProviderSettingsScreen: providers)
    }
}
