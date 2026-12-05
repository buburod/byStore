import SwiftUI
import ByStoreDomain
import ByStoreWorkflows
import ByStoreInfrastructure
import ByStoreWidgetShared

@main
struct ByStoreApp: App {
    private let decisionBroker = SceneDecisionBroker()
    private let appShell = UnavailableBootstrapShell()

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains(AccountAccessibilityRuntimeFixture.launchArgument) {
                AccountAccessibilityRuntimeFixture()
            } else {
                SceneRouterView(appShell: appShell, decisionBroker: decisionBroker)
            }
#else
            SceneRouterView(appShell: appShell, decisionBroker: decisionBroker)
#endif
        }
    }
}

/// No route or workflow authorities are registered in the current app target. Keep the scene
/// shell explicit and unavailable until real owner composition is supplied; never imply readiness.
private struct UnavailableBootstrapShell: AppShellPort {
    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        LaunchSnapshot(
            schemaReadiness: .notReady,
            configurationReadiness: .notReady,
            interruptedOperationIDs: [],
            onboardingSteps: []
        )
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        throw unavailableFailure
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {
        throw unavailableFailure
    }

    func transition(_ phase: AppScenePhase) async {}

    private var unavailableFailure: Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}
