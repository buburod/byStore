#if os(iOS)
import AppIntents
import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation

/// Borrowed input, valid only during the registered M08 copy-and-install call.
/// The application composition supplies the current target and owner services;
/// the intent never manufactures a scene, account or installation approval.
@available(iOS 17, *)
enum InstallIPAIntentInput: Sendable, CustomDebugStringConvertible {
    case file(URL)
    case bytes(Data)
    var debugDescription: String { "InstallIPAIntentInput(<redacted>)" }
}

@available(iOS 17, *)
actor InstallIPAIntentIngress {
    static let application = InstallIPAIntentIngress()
    typealias CopyAndInstall = @Sendable (InstallIPAIntentInput) async throws -> FullInstallation.Result
    private var service: CopyAndInstall?

    /// APP-0034 registers the authoritative composed InstallIpaShortcut. Until
    /// that production boundary exists, system-created intents fail closed.
    func register(_ service: @escaping CopyAndInstall) throws {
        guard self.service == nil else { throw InstallIPAIntentFailure(code: .conflictingIdentity) }
        self.service = service
    }

    func perform(_ file: IntentFile) async throws -> FullInstallation.Result {
        try Task.checkCancellation()
        guard let service else { throw InstallIPAIntentFailure(code: .unavailable) }
        if let url = file.fileURL {
            guard url.isFileURL else { throw InstallIPAIntentFailure(code: .invalidInput) }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return try await service(.file(url))
        }
        // IntentFile also supplies memory-backed values, including IPA data
        // without an NSItemProvider type representation. Borrow those bytes;
        // M08 remains responsible for bounded validation and protected copying.
        let bytes = file.data
        guard !bytes.isEmpty, bytes.count <= ProtectedFileStore.maximumFileBytes else {
            throw InstallIPAIntentFailure(code: .invalidInput)
        }
        try Task.checkCancellation()
        return try await service(.bytes(bytes))
    }
}

@available(iOS 17, *)
struct InstallIPAIntent: AppIntent {
    static var title: LocalizedStringResource { "Install IPA" }
    static var description: IntentDescription? { IntentDescription("Import an IPA and review its installation in byStore.") }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    @available(*, deprecated, message: "Use supportedModes on iOS 26 and newer.")
    static var openAppWhenRun: Bool { false }
    @available(iOS 26, *)
    static var supportedModes: IntentModes { .background }
    @available(iOS 27, *)
    static var allowedExecutionTargets: ExecutionTargets { .main }

    @Parameter(title: "IPA File") var ipaFile: IntentFile
    private let ingress: InstallIPAIntentIngress
    static var parameterSummary: some ParameterSummary { Summary("Install \(\.$ipaFile)") }
    init() { ingress = .application }
    init(file: IntentFile, ingress: InstallIPAIntentIngress) { self.ingress = ingress; self.ipaFile = file }

    func perform() async throws -> some IntentResult {
        do {
            switch try await ingress.perform(ipaFile) {
            case .installed(_, _, _, let cleanup):
                if let cleanup { throw cleanup }
                return .result()
            case .recoveryRequired(let recovery): throw recovery.failure
            }
        } catch is CancellationError {
            throw InstallIPAIntentFailure(code: .cancelled)
        } catch {
            throw InstallIPAIntentFailure(code: (error as? Failure)?.code
                ?? (error as? InstallIPAIntentFailure)?.code ?? .unavailable)
        }
    }
}

@available(iOS 17, *)
struct InstallIPAIntentFailure: Error, CustomLocalizedStringResourceConvertible, CustomDebugStringConvertible {
    let code: FailureCode
    var debugDescription: String { "InstallIPAIntentFailure(\(code))" }
    var localizedStringResource: LocalizedStringResource {
        switch code {
        case .cancelled: "The import was cancelled."
        case .deadlineExceeded: "The import expired. Open byStore and select the file again."
        default: "Open byStore to review the file, account and installation."
        }
    }
}
#endif
