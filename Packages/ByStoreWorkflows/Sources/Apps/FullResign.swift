import ByStoreDomain

/// Full resign is an explicit new attempt, rebuilt by M08 from its retained
/// immutable original and frozen customization plan. It is never a refresh fallback.
public struct FullResign: Sendable {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let installed: InstalledApplicationRecord
        public let installation: FullInstallation.Request

        public init(installed: InstalledApplicationRecord, installation: FullInstallation.Request) throws {
            let selected = ApplicationSelection.installed(id: installed.installedApplicationID, key: installed.key,
                revision: installed.revision)
            guard installation.command == .fullResign, installed.scope == installation.selection.scope,
                  installation.selection.selectedApplications == [selected],
                  installed.activity != .tombstone,
                  let original = installed.artifactID, let manifest = installed.manifestID,
                  installation.originalBundleID == installed.originalMainBundleID,
                  installation.acquisition.expectedDigest == original.digest,
                  installation.acquisition.releaseID == installed.releaseID,
                  let customization = installation.customization, customization.sourceManifestID == manifest else {
                throw Failure(classification: .init(domain: .application, code: .staleGeneration, phase: .validating,
                    retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .startNewAttempt),
                    operationID: installation.identity.operationID, attemptID: installation.attempt,
                    scope: installation.selection.scope)
            }
            self.installed = installed
            self.installation = installation
        }
        public var debugDescription: String { "FullResign.Request(<redacted>)" }
    }

    private let pipeline: FullInstallation
    public init(pipeline: FullInstallation) { self.pipeline = pipeline }

    public func execute(_ request: Request) async throws -> FullInstallation.Result {
        try await pipeline.execute(request.installation)
    }
}
