import ByStoreDomain

/// The location path uses the same M14 owner as audio so a mode change drains the
/// previous service before acquiring the next one.
@MainActor
public final class BackgroundLocationKeepalive {
    public typealias Interruption = @MainActor @Sendable (FailureCode) -> Void
    public typealias Start = @MainActor @Sendable (@escaping Interruption) throws -> Void
    public typealias ConsumeForegroundAction = @Sendable (RequestID, KeepalivePolicy) async throws -> Bool

    private let owner: BackgroundKeepalive
    private let driver: BackgroundKeepalive.Driver
    private let consume: ConsumeForegroundAction
    private let prompt: @MainActor @Sendable () throws -> Void

    public init(audio: BackgroundAudioKeepalive, start: @escaping Start,
                observe: @escaping @MainActor @Sendable () -> KeepaliveServiceDisposition,
                stop: @escaping @MainActor @Sendable () throws -> Void,
                consumeForegroundAction: @escaping ConsumeForegroundAction,
                requestPermission: @escaping @MainActor @Sendable () throws -> Void) {
        owner = audio.owner
        driver = .init(service: .location, mode: .location, start: start, observe: observe, stop: stop)
        consume = consumeForegroundAction
        prompt = requestPermission
    }

    /// The scene's one-use action authorizes a permission prompt. Receiving an
    /// OS grant never starts a service or authorizes background work implicitly.
    public func requestAuthorization(for policy: KeepalivePolicy, userAction: RequestID) async throws {
        try await owner.requestAuthorization(for: policy, using: driver, consume: {
            try await consume(userAction, policy)
        }, prompt: prompt)
    }

    public func update(_ policy: KeepalivePolicy, budget: BudgetLease?) async throws -> BackgroundAudioKeepalive.Outcome {
        try await owner.update(policy, budget: budget, using: driver)
    }
}
