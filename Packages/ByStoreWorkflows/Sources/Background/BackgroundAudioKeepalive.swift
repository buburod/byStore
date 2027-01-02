import ByStoreDomain
import Foundation

/// M14 admits audio through the same bounded lifetime used when changing services.
@MainActor
public final class BackgroundAudioKeepalive {
    public struct Authority: Sendable {
        public let policy: KeepalivePolicy
        public let configuration: M14BackgroundConfiguration
        public let activeBudget: BudgetLease?

        public init(policy: KeepalivePolicy, configuration: M14BackgroundConfiguration, activeBudget: BudgetLease?) {
            self.policy = policy
            self.configuration = configuration
            self.activeBudget = activeBudget
        }
    }

    public struct Outcome: Sendable {
        public let observation: KeepaliveServiceObservation
        public let cleanupFailure: Failure?
    }

    public typealias ReadAuthority = @Sendable (KeepalivePolicy) async throws -> Authority
    public typealias Interruption = @MainActor @Sendable () -> Void
    public typealias Start = @MainActor @Sendable (@escaping Interruption) throws -> Void

    let owner: BackgroundKeepalive
    private let start: Start
    private let readPlaying: @MainActor @Sendable () -> Bool
    private let stop: @MainActor @Sendable () throws -> Void

    public init(installationID: InstallationID, clock: any MonotonicClock, readAuthority: @escaping ReadAuthority,
                start: @escaping Start, readPlaying: @escaping @MainActor @Sendable () -> Bool,
                stop: @escaping @MainActor @Sendable () throws -> Void,
                wait: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        owner = BackgroundKeepalive(installationID: installationID, clock: clock, readAuthority: readAuthority, wait: wait)
        self.start = start
        self.readPlaying = readPlaying
        self.stop = stop
    }

    public func update(_ policy: KeepalivePolicy, budget: BudgetLease?) async throws -> Outcome {
        let driver = BackgroundKeepalive.Driver(service: .audio, mode: .audio, start: { [self] interrupted in
            try start { interrupted(.unavailable) }
        }, observe: { [self] in readPlaying() ? .runningObserved : .stoppedObserved }, stop: { [self] in try stop() })
        return try await owner.update(policy, budget: budget, using: driver)
    }
}
