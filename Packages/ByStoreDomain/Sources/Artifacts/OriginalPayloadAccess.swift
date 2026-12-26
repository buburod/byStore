import Foundation

/// One job's request for the complete original bytes under an exact M08 content key.
public struct OriginalPayloadRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let artifactID: ArtifactID
    public let byteCount: UInt64
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(artifactID: ArtifactID, byteCount: UInt64, operation: OperationIdentity,
                scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline) throws {
        guard (1...ArchivePolicy.maximumCompressedInputBytes).contains(byteCount) else {
            throw ArtifactContractFailure.invalid(operation: operation, scope: scope)
        }
        self.artifactID = artifactID
        self.byteCount = byteCount
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw ArtifactContractFailure.cancelled(operation: operation, scope: scope) }
        if deadline.isExpired(at: now) { throw ArtifactContractFailure.expired(operation: operation, scope: scope) }
    }

    public var description: String { "OriginalPayloadRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exact input for a borrower and its journal. The protected resource keeps its original
/// creation identity. The lease belongs to the current job.
public struct OriginalPayloadLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let lease: ArtifactLease
    public let resource: RecoveryResource

    public init(lease: ArtifactLease, file: ProtectedFileReference) throws {
        guard file.owner == .artifacts, file.revision == 2, file.scope == lease.scope,
              file.generations == lease.generations, file.id == lease.artifact.storageReferenceID,
              file.digest == lease.artifact.id.digest.digest, file.byteCount == lease.artifact.byteCount else {
            throw ArtifactContractFailure.stale(operation: lease.operation, scope: lease.scope)
        }
        let partition = try RecoveryPartition(family: .artifactFiles, scope: lease.scope,
                                              storage: .files(rootID: file.rootID))
        resource = try RecoveryResource(partition: partition, reference: .file(file))
        self.lease = lease
    }

    /// Checks the exact response before its caller takes responsibility for release.
    public func validateBinding(for request: OriginalPayloadRequest) throws {
        guard lease.operation == request.operation, lease.scope == request.scope, lease.generations == request.generations,
              lease.deadline.instant <= request.deadline.instant, lease.artifact.id == request.artifactID,
              lease.artifact.byteCount == request.byteCount else {
            throw ArtifactContractFailure.stale(operation: request.operation, scope: request.scope)
        }
    }

    public func validate(for request: OriginalPayloadRequest, at now: MonotonicInstant) throws {
        try request.validate(at: now)
        try validateBinding(for: request)
        if lease.deadline.isExpired(at: now) {
            throw ArtifactContractFailure.expired(operation: request.operation, scope: request.scope)
        }
    }

    public var description: String { "OriginalPayloadLease(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol OriginalPayloadOwnerPort: Sendable {
    func retainOriginal(_ request: OriginalPayloadRequest) async throws -> OriginalPayloadLease?
    func releaseOriginal(_ original: OriginalPayloadLease) async
}
