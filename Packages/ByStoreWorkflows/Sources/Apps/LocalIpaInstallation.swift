import ByStoreDomain

/// Files, URL/deep-link import and InstallIPAIntent supply the same M08-validated
/// import and frozen M11 target. Ingress adapters retain file/scene authority;
/// this workflow cannot turn a path, URL or shortcut into installation consent.
public struct LocalIpaInstallation: Sendable {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let installation: FullInstallation.Request
        public init(installation: FullInstallation.Request) throws {
            guard installation.command == .install, installation.acquisition.releaseID == nil,
                  installation.selection.selectedApplications.count == 1,
                  case .imported(let artifact, _, let original) = installation.selection.selectedApplications[0],
                  installation.acquisition.expectedDigest.map({ $0 == artifact.digest }) ?? true,
                  original == installation.originalBundleID else {
                throw Failure(classification: .init(domain: .application, code: .invalidInput, phase: .validating,
                    retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                    operationID: installation.identity.operationID, attemptID: installation.attempt,
                    scope: installation.selection.scope)
            }
            self.installation = installation
        }
        public var debugDescription: String { "LocalIpaInstallation.Request(<redacted>)" }
    }

    private let pipeline: FullInstallation
    public init(pipeline: FullInstallation) { self.pipeline = pipeline }

    public func execute(_ request: Request) async throws -> FullInstallation.Result {
        try await pipeline.execute(request.installation)
    }
}
