import ByStoreDomain

/// The M08 owner keeps the attempt reserved across capture, validation and publication.
public actor IpaAndAppDirectoryAcquisition {
    public typealias CurrentContext = @Sendable (OperationIdentity) async throws -> (scope: Scope, generations: ContextGenerations)
    public typealias Capture = @Sendable (
        AcquisitionSpec, AcquisitionPolicy, ArchivePolicy, StoreRevision,
        @escaping @Sendable () async throws -> Void
    ) async throws -> ArtifactLease

    private let current: CurrentContext
    private let clock: any MonotonicClock
    private let capture: Capture
    private var running = false

    public init(clock: any MonotonicClock, current: @escaping CurrentContext, capture: @escaping Capture) {
        self.clock = clock
        self.current = current
        self.capture = capture
    }

    public func acquire(
        _ input: AcquisitionSpec, policy: AcquisitionPolicy, archive: ArchivePolicy, expected: StoreRevision
    ) async throws -> ArtifactLease {
        guard !running else {
            throw Failure(classification: .init(domain: .artifact, code: .unavailable, phase: .acquiring,
                retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .startNewAttempt),
                operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
        }
        running = true
        defer { running = false }

        let current = current
        let clock = clock
        let check: @Sendable () async throws -> Void = {
            let context = try await current(input.operation)
            try input.validate(policy: policy, operation: input.operation, scope: context.scope,
                               generations: context.generations, at: clock.now())
        }
        // Reject cancellation, local validation errors and elapsed deadlines before touching authority.
        try input.validate(policy: policy, operation: input.operation, scope: input.scope,
                           generations: input.generations, at: clock.now())
        try await check()
        let result = try await capture(input, policy, archive, expected, check)
        try await check()
        try result.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        return result
    }
}
