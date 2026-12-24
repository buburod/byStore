import ByStoreDomain

/// The scoped M03 use case. Composition supplies the existing account writer and the
/// dependent job owners. Verification and selection publication remain inside M03.
public struct AccountSwitching: Sendable {
    public typealias Select = @Sendable (AccountSwitchRequest, any AccountSwitchDrainPort) async throws -> Void

    private let select: Select
    private let jobs: any AccountSwitchDrainPort
    private let clock: any MonotonicClock

    public init(select: @escaping Select, jobs: any AccountSwitchDrainPort, clock: any MonotonicClock) {
        self.select = select
        self.jobs = jobs
        self.clock = clock
    }

    public func switchAccount(_ request: AccountSwitchRequest) async throws {
        try request.validate(at: clock.now())
        try await select(request, jobs)
    }
}
