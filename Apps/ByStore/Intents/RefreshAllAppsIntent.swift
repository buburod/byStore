#if os(iOS)
import AppIntents
import ByStoreDomain
import Foundation

@available(iOS 17, *)
struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, ForegroundContinuableIntent {
    static let intentClassName = "RefreshAllIntent"
    static var title: LocalizedStringResource { "Refresh All Apps" }
    static var description: IntentDescription? { IntentDescription("Refresh eligible apps in byStore.") }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    @available(iOS 26, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    @available(iOS 27, *)
    static var allowedExecutionTargets: ExecutionTargets { .main }

    private let ingress: SiriRefreshIngress

    init() { ingress = .application }
    init(ingress: SiriRefreshIngress) { self.ingress = ingress }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await ingress.perform { _ in
                try await requestToContinueInForeground("Open byStore to continue this refresh.") { true }
            }
            switch result.outcome {
            case .newData: return .result(dialog: "Apps refreshed.")
            case .noData: return .result(dialog: "No apps needed refreshing.")
            case .deferred: throw RefreshAllAppsIntentFailure(code: .unavailable)
            case .failed(let failure, _): throw failure
            }
        } catch let failure as RefreshAllAppsIntentFailure {
            throw failure
        } catch is CancellationError {
            throw RefreshAllAppsIntentFailure(code: .cancelled)
        } catch {
            throw RefreshAllAppsIntentFailure(code: (error as? Failure)?.code ?? .unavailable)
        }
    }
}

@available(iOS 17, *)
struct RefreshAllAppsIntentFailure: Error, CustomLocalizedStringResourceConvertible, CustomDebugStringConvertible {
    let code: FailureCode
    var debugDescription: String { "RefreshAllAppsIntentFailure(\(code))" }

    var localizedStringResource: LocalizedStringResource {
        switch code {
        case .cancelled: "The refresh was cancelled."
        case .deadlineExceeded, .unknownOutcome, .partialEffect: "Open byStore to review the refresh outcome."
        default: "Open byStore to review refresh eligibility and continue."
        }
    }
}
#endif
