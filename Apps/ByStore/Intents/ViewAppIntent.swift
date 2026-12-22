#if os(iOS)
import AppIntents
import ByStoreDomain
import Foundation

/// System-created intents enter through this app-process registration. Only composition
/// installs a resolver, and the resolver must validate its current scene on every call.
@available(iOS 16, *)
actor ViewAppIntentIngress {
    static let application = ViewAppIntentIngress()
    private(set) var service: ViewAppAndShortcutDonation?

    func register(_ service: ViewAppAndShortcutDonation) throws {
        guard self.service == nil else { throw viewAppFailure(.conflictingIdentity) }
        self.service = service
    }
}

@available(iOS 16, *)
struct ViewAppEntity: AppEntity, CustomStringConvertible, CustomDebugStringConvertible {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Installed App" }
    static var defaultQuery: ViewAppEntityQuery { ViewAppEntityQuery() }

    let id: String
    let name: String

    init(_ option: ViewAppOption) {
        id = option.reference.shortcutID
        name = option.name.value
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
    var description: String { "ViewAppEntity(<redacted>)" }
    var debugDescription: String { description }
}

@available(iOS 16, *)
struct ViewAppEntityQuery: EntityQuery {
    private let ingress: ViewAppIntentIngress

    init() { self.init(ingress: .application) }

    init(ingress: ViewAppIntentIngress) {
        self.ingress = ingress
    }

    @available(iOS 27, *)
    static var allowedExecutionTargets: ExecutionTargets { .main }

    func entities(for identifiers: [String]) async throws -> [ViewAppEntity] {
        guard let service = await ingress.service else { return [] }
        return try await service.options(for: identifiers).map(ViewAppEntity.init)
    }

    func suggestedEntities() async throws -> [ViewAppEntity] {
        guard let service = await ingress.service else { return [] }
        return try await service.options().map(ViewAppEntity.init)
    }
}

@available(iOS 16, *)
struct ViewAppIntent: AppIntent {
    static var title: LocalizedStringResource { "View App" }
    static var description: IntentDescription? { IntentDescription("Show the selected installed app in byStore.") }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @available(*, deprecated, message: "Use supportedModes on iOS 26 and newer.")
    static var openAppWhenRun: Bool { true }

    @available(iOS 26, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @available(iOS 27, *)
    static var allowedExecutionTargets: ExecutionTargets { .main }

    @Parameter(title: "Installed App")
    var app: ViewAppEntity

    private let ingress: ViewAppIntentIngress

    static var parameterSummary: some ParameterSummary { Summary("View \(\.$app)") }

    init() { ingress = .application }

    init(app: ViewAppEntity, ingress: ViewAppIntentIngress = .application) {
        self.ingress = ingress
        self.app = app
    }

    func perform() async throws -> some IntentResult {
        do {
            guard ViewAppNavigation.hasRegisteredScheme(Bundle.main), let service = await ingress.service else {
                throw viewAppFailure(.unavailable)
            }
            let reference = try ViewAppReference(shortcutID: app.id)
            _ = try await service.view(reference, interaction: .foreground)
            return .result()
        } catch {
            throw ViewAppIntentFailure(code: (error as? Failure)?.code ?? .unavailable)
        }
    }
}

@available(iOS 16, *)
struct ViewAppIntentFailure: Error, CustomLocalizedStringResourceConvertible {
    let code: FailureCode

    var localizedStringResource: LocalizedStringResource {
        switch code {
        case .cancelled: "The request was cancelled."
        case .deadlineExceeded: "The request expired. Open byStore and try again."
        case .invalidInput, .staleGeneration: "Open byStore and select the installed app again."
        default: "This app is unavailable. Open byStore to check the selected app and account."
        }
    }
}
#endif
