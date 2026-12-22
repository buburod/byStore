import ByStoreDomain

/// The presence observation is independent of onboarding and account or signing readiness.
public struct FirstLaunchIdentityObservation: Hashable, Sendable, CustomStringConvertible {
    public let isFirstLaunch: Bool
    public let vault: LaunchVaultObservation

    public var description: String { "FirstLaunchIdentityObservation(<redacted>)" }
}

/// M01 consumes a scoped, read-only M17 observation. Restart always reads the durable P01
/// marker and obtains a new observation. Old credentials cannot establish an active identity.
struct FirstLaunchIdentityHygiene: Sendable {
    let vault: any LaunchVaultObservationPort
    let clock: any MonotonicClock
    let lifetimeNanoseconds: UInt64

    func observe(_ snapshot: ConfigSnapshot, operationID: OperationID) async throws -> FirstLaunchIdentityObservation {
        let requestedAt = clock.now()
        let deadline = try MonotonicDeadline.after(nanoseconds: lifetimeNanoseconds, using: clock)
        let request = try LaunchVaultRequest(
            operationID: operationID,
            configurationSnapshotID: snapshot.id,
            requestedAt: requestedAt,
            deadline: deadline
        )
        let observation: LaunchVaultObservation
        do {
            observation = try await vault.observeLaunchVault(request)
        } catch {
            try request.validate(at: clock.now())
            if let failure = error as? Failure,
               failure.operationID == nil || failure.operationID == operationID,
               failure.scope == nil || failure.scope == request.scope {
                throw failure
            }
            if error is CancellationError { throw request.failure(.cancelled) }
            throw request.failure(.unavailable)
        }
        try observation.validate(for: request, at: clock.now())
        return FirstLaunchIdentityObservation(isFirstLaunch: snapshot.applicationLaunchState?.firstLaunch == nil,
                                              vault: observation)
    }
}
