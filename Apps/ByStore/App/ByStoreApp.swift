import SwiftUI
import ByStoreDomain
import ByStoreWorkflows
import ByStoreInfrastructure
import ByStoreWidgetShared

@main
struct ByStoreApp: App {
    private let decisionBroker = SceneDecisionBroker()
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
                                onboardingCompletion: Self.recoveryStartup)
            }
#else
            SceneRouterView(appShell: Self.appShell, decisionBroker: decisionBroker,
                                onboardingCompletion: Self.recoveryStartup)
#endif
        }
    }
}
