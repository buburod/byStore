import Foundation
@_spi(PrivateStore) import ByStoreDomain

/// In-process coordinator for local configuration fixtures.
///
/// Replacement only serializes this instance's own observations. Production admission requires
/// durable owner transition evidence and startup restoration through the shared writer.
public actor ConfigurationGenerationFenceCoordinator: ConfigurationGenerationFence {
    private var generationsByScope: [Scope: ContextGenerations]
    private var activeScopes: Set<Scope> = []
    private let clock: any MonotonicClock

    public init(initial: [Scope: ContextGenerations] = [:]) {
        self.init(initial: initial, clock: ConfigurationGenerationFenceCoordinatorClock())
    }

    public init(initial: [Scope: ContextGenerations], clock: any MonotonicClock) {
        self.generationsByScope = initial
        self.clock = clock
    }

    public func currentGenerations(for scope: Scope) async throws -> ContextGenerations {
        guard let generations = generationsByScope[scope] else {
            throw Self.failure(.unavailable, scope: scope)
        }
        return generations
    }

    /// Registers or replaces authoritative generations. Replacement is intentionally refused
    /// during a mutation; the owner must retry after the transaction boundary has closed.
    public func replace(_ generations: ContextGenerations, for scope: Scope) throws {
        guard !activeScopes.contains(scope) else {
            throw Self.failure(.staleGeneration, scope: scope)
        }
        generationsByScope[scope] = generations
    }

    public func withExclusiveMutation(
        scope: Scope,
        expected: ContextGenerations,
        operation: OperationIdentity,
        deadline: MonotonicDeadline,
        body: @escaping @Sendable () async throws -> CommitReceipt
    ) async throws -> CommitReceipt {
        guard !Task.isCancelled else {
            throw Self.failure(.cancelled, operation: operation, scope: scope)
        }
        guard !deadline.isExpired(at: clock.now()) else {
            throw Self.failure(.deadlineExceeded, operation: operation, scope: scope)
        }
        guard generationsByScope[scope] == expected else {
            throw Self.failure(.staleGeneration, operation: operation, scope: scope)
        }
        guard activeScopes.insert(scope).inserted else {
            throw Self.failure(.unavailable, operation: operation, scope: scope)
        }
        defer { activeScopes.remove(scope) }

        do {
            let receipt = try await body()
            guard generationsByScope[scope] == expected else {
                // This should be unreachable because `replace` is fenced above. Keep the
                // invariant fail-closed if a future owner adapter adds another update path.
                throw Self.failure(.unknownOutcome, operation: operation, scope: scope)
            }
            return receipt
        } catch {
            throw error
        }
    }

    private static func failure(
        _ code: FailureCode,
        operation: OperationIdentity? = nil,
        scope: Scope
    ) -> Failure {
        let classification = FailureClassification(
            domain: code == .cancelled ? .cancellation : .configuration,
            code: code,
            phase: .committing,
            retry: code == .unknownOutcome ? .afterReconciliation : .newAttempt,
            effectCertainty: code == .cancelled ? .cancelled : (code == .unknownOutcome ? .unknown : .unavailable),
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .repairConfiguration
        )
        return Failure(
            classification: classification,
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }
}

private struct ConfigurationGenerationFenceCoordinatorClock: MonotonicClock, Sendable {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}
