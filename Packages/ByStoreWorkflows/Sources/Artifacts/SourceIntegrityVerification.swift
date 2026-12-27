import ByStoreDomain

public enum SourceIntegrityCheck: Hashable, Sendable {
    case platform, minimumOS, bundleIdentifier, checksum, fileSize, appVersion, buildVersion
}

public enum SourceBundleMatch: Hashable, Sendable {
    case unchecked
    case exact
    case ignitedAlias
    /// The original remains immutable. Any identity change needs the existing owner plan.
    case dolphinCustomizationRequired
}

public struct SourceIntegrityResult: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let artifact: ArtifactID
    public let manifest: ManifestID
    public let operation: OperationIdentity
    public let release: ReleaseID?
    public let configurationRevision: ConfigurationRevision
    public let checks: [SourceIntegrityCheck]
    public let bundleMatch: SourceBundleMatch

    fileprivate init(artifact: ArtifactID, manifest: ManifestID, operation: OperationIdentity, release: ReleaseID?,
                     configurationRevision: ConfigurationRevision, checks: [SourceIntegrityCheck], bundleMatch: SourceBundleMatch) {
        self.artifact = artifact
        self.manifest = manifest
        self.operation = operation
        self.release = release
        self.configurationRevision = configurationRevision
        self.checks = checks
        self.bundleMatch = bundleMatch
    }

    public var description: String { "SourceIntegrityResult(<redacted>)" }
    public var debugDescription: String { description }
}

/// Applies frozen M08 preferences to source declarations. Actual acquisition and metadata
/// inspection still establish mandatory byte integrity and confinement. A result carries no
/// signature, provisioning, peer or installation authority.
public struct SourceIntegrityVerification: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let acquisition: AcquisitionSpec
    private let release: ReleaseDescriptor?
    private let revision: ConfigurationRevision
    private let policy: M08VerificationPolicy
    private let targetOS: CatalogOSVersion
    private let platform: ReleasePlatformID

    /// Take the original selection returned by M09. Only its optional feed expectations
    /// are subject to SET-085/086. Explicit constraints for a noncatalog import remain intact.
    public init(selection input: AcquisitionSpec, release: ReleaseDescriptor?, context: FrozenContext,
                configuration: M08FrozenJobConfiguration, targetOS: CatalogOSVersion, platform: ReleasePlatformID) throws {
        guard input.operation.operationID == context.operationID, input.scope == context.scope,
              input.generations == context.generations, context.configurationRevision == configuration.revision,
              configuration.scope.identity.installationID == context.scope.installationID else {
            throw sourceFailure(.staleGeneration, input)
        }
        let policy = configuration.configuration.verificationPolicy
        if let release {
            let application = release.key.sourceApplication
            guard input.releaseID == release.id, input.scope.sourceID == application.sourceID,
                  input.scope.appID == .catalog(application), input.source == .remote(release.artifactURL),
                  input.expectedDigest == release.contentDigest, input.expectedByteCount == release.expectedByteCount,
                  release.key.platform == platform, release.operatingSystems.contains(targetOS) else {
                throw sourceFailure(.staleGeneration, input)
            }
            acquisition = try AcquisitionSpec(download: input.download, operation: input.operation, scope: input.scope,
                generations: input.generations, source: input.source,
                expectedDigest: policy.verifyChecksum ? release.contentDigest : nil,
                expectedByteCount: policy.shouldVerifyFileSize(expectedSizeAvailable: release.expectedByteCount != nil)
                    ? release.expectedByteCount : nil, releaseID: input.releaseID, deadline: input.deadline)
        } else {
            guard input.releaseID == nil else { throw sourceFailure(.staleGeneration, input) }
            acquisition = input
        }
        self.release = release
        self.revision = configuration.revision
        self.policy = policy
        self.targetOS = targetOS
        self.platform = platform
    }

    public func verify(
        _ input: ArtifactLease, metadata: BundleMetadata, scope: Scope, generations: ContextGenerations,
        sourceGeneration: SourceGeneration?, at now: MonotonicInstant
    ) throws -> SourceIntegrityResult {
        try input.validate(operation: acquisition.operation, scope: scope, generations: generations, at: now)
        guard !acquisition.deadline.isExpired(at: now) else { throw sourceFailure(.deadlineExceeded, acquisition) }
        guard scope == acquisition.scope, generations == acquisition.generations,
              input.deadline.instant <= acquisition.deadline.instant,
              release.map({ $0.catalogRevision.sourceGeneration == sourceGeneration }) ?? true else {
            throw sourceFailure(.staleGeneration, acquisition)
        }
        guard metadata.manifest.artifactID == input.artifact.id,
              input.artifact.manifestID.map({ $0 == metadata.manifest.id }) ?? true,
              metadata.manifest.platform == platform else {
            throw sourceFailure(.integrityFailure, acquisition)
        }

        var checks: [SourceIntegrityCheck] = [.platform]
        if policy.verifyMinimumOSVersion, let declared = metadata.manifest.minimumOSVersion {
            guard let minimum = try? CatalogOSVersion(declared), minimum <= targetOS else {
                throw sourceFailure(.invalidInput, acquisition)
            }
            checks.append(.minimumOS)
        }
        if let digest = acquisition.expectedDigest {
            guard digest == input.artifact.id.digest else { throw sourceFailure(.integrityFailure, acquisition) }
            checks.append(.checksum)
        }
        if let byteCount = acquisition.expectedByteCount {
            guard byteCount == input.artifact.byteCount else { throw sourceFailure(.integrityFailure, acquisition) }
            checks.append(.fileSize)
        }

        var match: SourceBundleMatch = .unchecked
        if let release {
            let declared = release.key.sourceApplication.originalBundleID
            let observed = metadata.manifest.originalMainBundleID
            if declared.rawValue == "me.oatmealdome.dolphinios-njb", observed != declared {
                match = .dolphinCustomizationRequired
            } else if policy.verifyBundleIdentifier {
                if declared == observed { match = .exact }
                else if Self.ignitedIdentities.contains(declared.rawValue), Self.ignitedIdentities.contains(observed.rawValue) {
                    match = .ignitedAlias
                } else { throw sourceFailure(.integrityFailure, acquisition) }
                checks.append(.bundleIdentifier)
            }
            if policy.verifyAppVersion {
                guard release.key.version == metadata.version else { throw sourceFailure(.integrityFailure, acquisition) }
                checks.append(.appVersion)
                if let build = release.key.build {
                    guard build == metadata.build else { throw sourceFailure(.integrityFailure, acquisition) }
                    checks.append(.buildVersion)
                }
            }
        }
        return SourceIntegrityResult(artifact: input.artifact.id, manifest: metadata.manifest.id, operation: input.operation,
            release: acquisition.releaseID, configurationRevision: revision, checks: checks, bundleMatch: match)
    }

    private static let ignitedIdentities: Set<String> = ["ny.litritt.ignited", "com.litritt.ignited"]
    public var description: String { "SourceIntegrityVerification(<redacted>)" }
    public var debugDescription: String { description }
}

private func sourceFailure(_ code: FailureCode, _ input: AcquisitionSpec) -> Failure {
    let domain: FailureDomain = code == .integrityFailure ? .security : code == .deadlineExceeded ? .cancellation : .artifact
    return Failure(classification: .init(domain: domain, code: code, phase: .inspected,
        retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
        operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
}
