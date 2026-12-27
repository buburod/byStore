import ByStoreDomain

/// Acquires the existing M08 original-payload hold for the entire metadata read.
public actor MetadataInspection {
    public typealias Inspect = @Sendable (OriginalPayloadLease, ArchivePolicy) async throws -> BundleMetadata

    private let originals: any OriginalPayloadOwnerPort
    private let current: IpaAndAppDirectoryAcquisition.CurrentContext
    private let inspectOriginal: Inspect
    private let clock: any MonotonicClock

    public init(originals: any OriginalPayloadOwnerPort, clock: any MonotonicClock,
                current: @escaping IpaAndAppDirectoryAcquisition.CurrentContext, inspect: @escaping Inspect) {
        self.originals = originals
        self.clock = clock
        self.current = current
        self.inspectOriginal = inspect
    }

    public func inspect(_ input: ArtifactLease, policy: ArchivePolicy) async throws -> BundleMetadata {
        try await check(input)
        let request = try OriginalPayloadRequest(artifactID: input.artifact.id, byteCount: input.artifact.byteCount,
            operation: input.operation, scope: input.scope, generations: input.generations, deadline: input.deadline)
        guard let original = try await originals.retainOriginal(request) else { throw failure(.unavailable, input) }
        // Release only an owner hold known to belong to this exact operation.
        try original.validateBinding(for: request)
        let metadata: BundleMetadata
        do {
            try await check(input)
            guard original.lease.artifact == input.artifact else { throw failure(.staleGeneration, input) }
            try original.validate(for: request, at: clock.now())
            metadata = try await inspectOriginal(original, policy)
            try await check(input)
            guard metadata.manifest.artifactID == input.artifact.id,
                  input.artifact.manifestID.map({ $0 == metadata.manifest.id }) ?? true else {
                throw failure(.integrityFailure, input)
            }
        } catch {
            await originals.releaseOriginal(original)
            if let error = error as? Failure { throw error }
            throw failure(error is CancellationError ? .cancelled : .persistenceFailure, input)
        }
        await originals.releaseOriginal(original)
        try await check(input)
        return metadata
    }

    private func check(_ input: ArtifactLease) async throws {
        try input.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        let state = try await current(input.operation)
        try input.validate(operation: input.operation, scope: state.scope, generations: state.generations, at: clock.now())
    }

    private func failure(_ code: FailureCode, _ input: ArtifactLease) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .artifact, code: code, phase: .inspected,
            retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
    }
}
