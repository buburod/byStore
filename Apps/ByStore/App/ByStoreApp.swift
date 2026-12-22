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

    private static var appShell: any AppShellPort {
        if let recoveryStartup { return recoveryStartup }
        return UnavailableBootstrapShell()
    }

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains(AccountAccessibilityRuntimeFixture.launchArgument) {
                AccountAccessibilityRuntimeFixture()
            } else {
                SceneRouterView(appShell: Self.appShell, decisionBroker: decisionBroker,
                                onboardingCompletion: Self.recoveryStartup, deepLinkInstallation: deepLinkInstallation)
            }
#else
            SceneRouterView(appShell: Self.appShell, decisionBroker: decisionBroker,
                            onboardingCompletion: Self.recoveryStartup, deepLinkInstallation: deepLinkInstallation)
#endif
        }
    }
}
