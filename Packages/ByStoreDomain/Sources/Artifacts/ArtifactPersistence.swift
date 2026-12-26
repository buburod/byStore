import Foundation

/// A protected download checkpoint. The originating M08 operation retains the URL and transfer
/// policy; these fingerprints allow exact revalidation without storing URL credentials or paths.
public struct ArtifactDownloadCheckpoint: Hashable, Codable, Sendable, CustomDebugStringConvertible {
    public let identity: DownloadIdentity
    public let source: SHA256Digest
    public let redirects: [SHA256Digest]
    public let strongValidator: SHA256Digest?
    public let expectedDigest: ArtifactContentDigest?
    public let expectedBytes: UInt64?
    public let releaseID: ReleaseID?
    public let completed: Bool
    public let deadline: OperationDeadline

    public init(identity: DownloadIdentity, source: SHA256Digest, redirects: [SHA256Digest],
                strongValidator: SHA256Digest?, expectedDigest: ArtifactContentDigest?,
                expectedBytes: UInt64?, releaseID: ReleaseID?, completed: Bool, deadline: OperationDeadline) throws {
        guard redirects.count <= AcquisitionPolicy.maximumSupportedRedirects,
              expectedBytes.map({ (1...ArchivePolicy.maximumCompressedInputBytes).contains($0) }) ?? true,
              deadline.instant.timeIntervalSinceReferenceDate.isFinite,
              completed || strongValidator != nil else {
            throw ArtifactContractFailure.invalid()
        }
        self.identity = identity
        self.source = source
        self.redirects = redirects
        self.strongValidator = strongValidator
        self.expectedDigest = expectedDigest
        self.expectedBytes = expectedBytes
        self.releaseID = releaseID
        self.completed = completed
        self.deadline = deadline
    }

    public func matchesResume(identity: DownloadIdentity, source: SHA256Digest,
                              redirects: [SHA256Digest], strongValidator: SHA256Digest, at now: Date) -> Bool {
        !completed && !deadline.isExpired(at: now) && self.identity == identity && self.source == source
            && self.redirects == redirects && self.strongValidator == strongValidator
    }

    public var debugDescription: String { "ArtifactDownloadCheckpoint(<redacted>)" }
}

/// A verified output remains attributable to the complete frozen signing input. This metadata
/// cannot restore a SigningPlan, a vault lease or authority to reuse an output.
public struct ArtifactSigningInputs: Hashable, Codable, Sendable, CustomDebugStringConvertible {
    public let parent: ArtifactID
    public let inputManifest: ManifestID
    public let plan: ArtifactPlanDigest
    public let customization: ArtifactPlanDigest?
    public let configurationRevision: ConfigurationRevision
    public let enginePolicyRevision: UInt64
    public let certificate: CertificateID
    public let key: KeyID

    public init(_ plan: SigningPlan) {
        parent = plan.sourceArtifactID
        inputManifest = plan.manifestID
        self.plan = plan.artifactPlanDigest
        customization = plan.customizationDigest
        configurationRevision = plan.context.configurationRevision
        enginePolicyRevision = plan.enginePolicyRevision
        certificate = plan.identitySelection.signingKey.certificateID
        key = plan.identitySelection.signingKey.keyID
    }

    public var debugDescription: String { "ArtifactSigningInputs(<redacted>)" }
}

@_spi(PrivateStore)
public enum ArtifactOwnerNaturalKey: Hashable, Codable, Sendable {
    case acquired(ArtifactID)
    case manifest(ManifestID)
    case download(DownloadIdentity)
    case signed(SigningArtifactID)
    case retention(OperationIdentity)
}

@_spi(PrivateStore)
public struct ArtifactOwnershipRecord: Hashable, Sendable, CustomDebugStringConvertible {
    public enum Subject: Hashable, Sendable {
        case acquired(ArtifactRef)
        case inspected(BundleManifest, parent: ArtifactRef)
        case download(ArtifactDownloadCheckpoint)
        case signed(SigningArtifact, inputs: ArtifactSigningInputs, parent: ProtectedFileReference)
        case retention(ConfigurationRetentionApproval)
    }

    public let subject: Subject
    public let file: ProtectedFileReference
    public let retired: Bool

    public init(subject: Subject, file: ProtectedFileReference, retired: Bool = false) throws {
        guard file.owner == .artifacts, file.revision == 2,
              (1...ArchivePolicy.maximumExpandedBytes).contains(file.byteCount) else {
            throw ArtifactContractFailure.invalid(operation: file.operation, scope: file.scope)
        }
        func matches(_ artifact: ArtifactRef) -> Bool {
            artifact.storageReferenceID == file.id && artifact.id.digest.digest == file.digest
                && artifact.byteCount == file.byteCount
        }
        let valid: Bool
        switch subject {
        case .acquired(let artifact):
            valid = matches(artifact) && file.byteCount <= ArchivePolicy.maximumCompressedInputBytes
        case .inspected(let manifest, let parent):
            valid = matches(parent) && manifest.artifactID == parent.id
                && (parent.manifestID == nil || parent.manifestID == manifest.id)
        case .download(let checkpoint):
            valid = checkpoint.deadline.instant.timeIntervalSinceReferenceDate.isFinite
                && checkpoint.redirects.count <= AcquisitionPolicy.maximumSupportedRedirects
                && file.byteCount <= ArchivePolicy.maximumCompressedInputBytes
                && (checkpoint.expectedBytes.map {
                    $0 <= ArchivePolicy.maximumCompressedInputBytes
                        && (checkpoint.completed ? $0 == file.byteCount : file.byteCount < $0)
                } ?? true)
                && (checkpoint.completed
                    ? checkpoint.expectedDigest.map { $0.digest == file.digest } ?? true
                    : checkpoint.strongValidator != nil)
        case .signed(let output, let inputs, let parent):
            valid = matches(output.artifact) && output.operation == file.operation
                && parent.owner == .artifacts && parent.revision == 2 && parent.id != file.id
                && parent.scope == file.scope && parent.generations == file.generations
                && parent.digest == output.parentArtifactID.digest.digest
                && inputs.parent == output.parentArtifactID && inputs.inputManifest == output.inputManifestID
                && inputs.plan == output.signingPlanDigest && inputs.certificate == output.certificateID
                && inputs.enginePolicyRevision > 0
        case .retention(let approval):
            valid = approval.action == .retain && approval.protectedFile == file
                && approval.operation == file.operation && approval.artifactID.digest.digest == file.digest
                && approval.scope.identity == file.scope && approval.generations == file.generations
        }
        guard valid else { throw ArtifactContractFailure.invalid(operation: file.operation, scope: file.scope) }
        self.subject = subject
        self.file = file
        self.retired = retired
    }

    public var key: StoreRecordKey {
        let subjectKey: ArtifactOwnerNaturalKey
        switch subject {
        case .acquired(let value): subjectKey = .acquired(value.id)
        case .inspected(let value, _): subjectKey = .manifest(value.id)
        case .download(let value): subjectKey = .download(value.identity)
        case .signed(let value, _, _): subjectKey = .signed(value.id)
        case .retention(let value): subjectKey = .retention(value.operation)
        }
        return .artifactOwner(scope: file.scope, generations: file.generations, subject: subjectKey)
    }

    public var legacyKey: StoreRecordKey? {
        switch subject {
        case .acquired(let value): .artifact(value.id)
        case .signed(let value, _, _): .signingArtifact(value.id)
        default: nil
        }
    }

    public func matchesLegacy(_ record: OwnerStoreRecord) -> Bool {
        switch subject {
        case .acquired(let value): record == .artifact(value)
        case .signed(let value, _, _): record == .signingArtifact(value)
        default: false
        }
    }

    public var files: [ProtectedFileReference] {
        if case .signed(_, _, let parent) = subject { return [file, parent] }
        return [file]
    }

    public var debugDescription: String { "ArtifactOwnershipRecord(<redacted>)" }
}
