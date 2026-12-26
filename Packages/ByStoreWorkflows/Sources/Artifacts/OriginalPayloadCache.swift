import ByStoreDomain

/// Holds the M08 lease while a reinstall, update or backup job uses its immutable original.
/// The borrower can persist the exact resource in its existing operation journal when its
/// recovery or readback must outlive the job's process lease.
public struct OriginalPayloadCache: Sendable {
    private let owner: any OriginalPayloadOwnerPort
    private let clock: any MonotonicClock

    public init(owner: any OriginalPayloadOwnerPort, clock: any MonotonicClock) {
        self.owner = owner
        self.clock = clock
    }

    public func withOriginal<Result: Sendable>(
        _ request: OriginalPayloadRequest,
        use: @Sendable (OriginalPayloadLease) async throws -> Result
    ) async throws -> Result? {
        try request.validate(at: clock.now())
        guard let original = try await owner.retainOriginal(request) else {
            try request.validate(at: clock.now())
            return nil
        }
        try original.validateBinding(for: request)
        do {
            try original.validate(for: request, at: clock.now())
            let result = try await use(original)
            await owner.releaseOriginal(original)
            return result
        } catch {
            await owner.releaseOriginal(original)
            throw error
        }
    }
}
