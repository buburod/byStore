@_spi(ProviderRegistryTransfer) import ByStoreDomain
import CryptoKit
import Darwin
import Foundation

/// M08 adapter for one user-picked registry import at a time. The immutable original is
/// promoted in M17 before preview; only a committed M02 retention receipt selects it.
@_spi(ProviderRegistryTransfer) public actor ProviderRegistryFileAccess: ProviderRegistryArtifactReader, ConfigurationRetentionAuthority,
    RetainedProviderRegistryReader
{
    private struct Input {
        let artifact: ArtifactRef
        let file: ProtectedFileReference
        let fileName: String
        let deadline: MonotonicDeadline
        var lease: ConfigurationArtifactLease?
        var approval: ConfigurationRetentionApproval?
    }

    private let files: ProtectedFileStore
    private let scope: SettingScope
    private let rootID: UUID
    private let clock: any MonotonicClock
    private let registrationID = UUID()
    private let instanceID = UUID()
    private var input: Input?
    private var staging = false

    public init(files: ProtectedFileStore, installationID: InstallationID, rootID: UUID,
                clock: any MonotonicClock = ProtectedFileSystemClock()) throws {
        self.files = files
        scope = try SettingScope(installationID: installationID)
        self.rootID = rootID
        self.clock = clock
    }

    /// The URL comes from the user's file picker and is never retained, logged or sent to M02.
    public func retainSelectedFile(
        _ url: URL, operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ArtifactRef {
        try check(deadline)
        guard url.isFileURL, !staging else { throw failure(.invalidInput) }
        guard input == nil || input?.deadline.isExpired(at: clock.now()) == true else { throw failure(.unavailable) }
        staging = true
        defer { staging = false }
        let source = try readSelectedFile(url, deadline: deadline)
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: source)))
        let stage = try ProtectedFileStage(id: UUID(), source: .providerRegistryImport, operation: operation,
            scope: scope.identity, generations: ContextGenerations(), digest: digest,
            byteCount: UInt64(source.count), deadline: deadline)
        let authority = try FileScope(rootID: rootID, owner: .artifacts, operation: operation, scope: scope.identity,
                                      generations: stage.generations, allowedActions: [.write, .rename], deadline: deadline)
        let staged = try await files.stageRegistryFile(stage, bytes: source, authorization: authority)
        let reference: ProtectedFileReference
        switch staged.outcome {
        case .staged(let file): reference = file
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw failure(.integrityFailure)
        }
        let promotion = try await files.files(.promote(reference, expectedRevision: reference.revision), authorization: authority)
        let file: ProtectedFileReference
        switch promotion.outcome {
        case .promoted(let promoted): file = promoted
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw failure(.integrityFailure)
        }
        let artifact = try ArtifactRef(id: ArtifactID(digest: ArtifactContentDigest(digest: digest),
                                                     kind: ArtifactKindID("provider-registry-json")),
                                       byteCount: file.byteCount, storageReferenceID: file.id)
        input = Input(artifact: artifact, file: file, fileName: url.lastPathComponent, deadline: deadline)
        return artifact
    }

    /// Retires only the in-memory admission after success or a known rejection. Exact file
    /// bindings and uncertain outcomes stay with M17's existing recovery inventory.
    public func closeSelection(_ artifact: ArtifactRef, operation: OperationIdentity) {
        guard let input, input.artifact == artifact, input.file.operation == operation, input.lease == nil else { return }
        self.input = nil
    }

    public func acquire(_ request: ConfigurationArtifactReadRequest) async throws -> ConfigurationArtifactLease {
        try request.validate(at: clock.now())
        guard var input, input.lease == nil,
              request.artifact == input.artifact, request.operation == input.file.operation,
              request.scope == scope, request.generations == input.file.generations,
              !input.deadline.isExpired(at: clock.now()) else { throw failure(.staleGeneration) }
        let deadline = MonotonicDeadline(instant: min(input.deadline.instant, request.deadline.instant))
        let lease = try ConfigurationArtifactLease(id: UUID(), artifact: input.artifact, protectedFile: input.file,
            operation: request.operation, scope: scope, generations: request.generations,
            artifactRevision: input.file.revision, holderRevision: 1, deadline: deadline, issuedAt: clock.now())
        input.lease = lease
        self.input = input
        return lease
    }

    public func readCandidate(_ lease: ConfigurationArtifactLease) async throws -> ConfigurationCandidate {
        throw failure(.unavailable)
    }

    public func readProviderRegistryFile(_ lease: ConfigurationArtifactLease) async throws -> Data {
        guard input?.lease == lease else { throw failure(.staleGeneration) }
        let bytes = try await verifiedData(lease.protectedFile, deadline: lease.deadline)
        guard input?.lease == lease else { throw failure(.staleGeneration) }
        return bytes
    }

    public func release(_ lease: ConfigurationArtifactLease) async throws {
        guard input?.lease == lease else { throw failure(.staleGeneration) }
        input?.lease = nil
    }

    public func authorize(_ request: ConfigurationRetentionRequest) async throws -> ConfigurationRetentionApproval {
        try check(request.lease.deadline)
        guard input?.lease == request.lease, input?.approval == nil, request.action == .retain else {
            throw failure(.staleGeneration)
        }
        let approval = try ConfigurationRetentionApproval(id: UUID(), request: request,
            authorityRegistrationID: registrationID, authorityInstanceID: instanceID, authorityRevision: 1,
            expiresAt: Date().addingTimeInterval(60))
        input?.approval = approval
        return approval
    }

    public func abandon(_ approval: ConfigurationRetentionApproval) async throws {
        if input?.approval == approval { input?.approval = nil }
    }

    /// A reopened owner can read only the exact retained original. It is reparsed by M04;
    /// this adapter never sends raw original bytes to Files, sharing or a network service.
    public func readRetainedOriginal(_ reference: ConfigurationRetainedReference, deadline: MonotonicDeadline) async throws -> Data {
        guard reference.state == .retained, reference.registryFileName != nil, reference.scope == scope.identity,
              reference.protectedFile.rootID == rootID, reference.artifact.storageReferenceID == reference.protectedFile.id else {
            throw failure(.staleGeneration)
        }
        return try await verifiedData(reference.protectedFile, deadline: deadline)
    }

    func verifyCommitment(
        _ reference: ConfigurationRetainedReference, deadline: MonotonicDeadline, admission: PrivateStoreResourceAdmission
    ) async throws {
        guard let input, let receipt = input.approval, receipt.id == reference.approvalID,
              receipt.protectedFile == reference.protectedFile, reference.registryFileName == input.fileName,
              receipt.expiresAt > Date() else {
            throw failure(.staleGeneration)
        }
        try await files.verifyFileCommitments([reference.protectedFile], owner: .artifacts, deadline: deadline,
                                              operation: reference.operation, admission: admission)
    }

    private func verifiedData(_ file: ProtectedFileReference, deadline: MonotonicDeadline) async throws -> Data {
        try check(deadline)
        guard file.byteCount <= ConfigurationArtifactReadRequest.maximumCandidateBytes else { throw failure(.invalidInput) }
        let authority = try FileScope(rootID: rootID, owner: .artifacts, operation: file.operation, scope: scope.identity,
                                      generations: file.generations, allowedActions: [.read], deadline: deadline)
        let read = try await files.files(.read(file, leaseDeadline: deadline), authorization: authority)
        switch read.outcome {
        case .readLease(let lease):
            let captured = RegistryFileBytes()
            try await files.withBorrowedFile(lease, authorization: authority) { raw in
                captured.set(Data(raw))
            }
            try check(deadline)
            guard let bytes = captured.get() else { throw failure(.integrityFailure) }
            return bytes
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw failure(.integrityFailure)
        }
    }

    private func readSelectedFile(_ url: URL, deadline: MonotonicDeadline) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard descriptor >= 0 else { throw failure(.unavailable) }
        defer { _ = Darwin.close(descriptor) }
        let limit = Int(ConfigurationArtifactReadRequest.maximumCandidateBytes)
        var details = stat()
        guard fstat(descriptor, &details) == 0, details.st_mode & S_IFMT == S_IFREG,
              details.st_size > 0, details.st_size <= limit else { throw failure(.invalidInput) }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        repeat {
            try check(deadline)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count <= limit - result.count else { throw failure(.invalidInput) }
            result.append(contentsOf: buffer.prefix(count))
        } while true
        guard result.count == details.st_size else { throw failure(.integrityFailure) }
        return result
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded) }
    }

    private func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .persistence,
            code: code, phase: .acquiring, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), scope: scope.identity)
    }
}

/// ProtectedFileStore borrows on its own actor. Only the exact synchronous callback can
/// populate the temporary bounded buffer.
private final class RegistryFileBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?

    func set(_ value: Data) { lock.withLock { bytes = value } }
    func get() -> Data? { lock.withLock { bytes } }
}
