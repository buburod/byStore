import ByStoreDomain
import Foundation

/// M14 owns one idle-timer binding per installation. The setting is sampled for the
/// admitted operation; the timer is an ephemeral screen preference, independent of P13.
@MainActor
public final class IdleTimerManagement {
    public struct Outcome<Value: Sendable>: Sendable {
        public let result: Result<Value, Failure>
        public let idleTimerFailure: Failure?
        public let restorationFailure: Failure?
    }

    public typealias ReadPolicy = @Sendable (FrozenContext) async throws -> BackgroundTriggerLifecycle.PolicyWitness
    public typealias ReadTimer = @MainActor @Sendable () throws -> Bool
    public typealias WriteTimer = @MainActor @Sendable (Bool) throws -> Void

    private struct Restoration {
        let scope: Scope
        let operationID: OperationID
    }

    private let installationID: InstallationID
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let readPolicy: ReadPolicy
    private let readTimer: ReadTimer
    private let writeTimer: WriteTimer
    private var borrowers = 0
    private var restoration: Restoration?

    public init(installationID: InstallationID, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date, readPolicy: @escaping ReadPolicy,
                readTimer: @escaping ReadTimer, writeTimer: @escaping WriteTimer) {
        self.installationID = installationID
        self.clock = clock
        self.wallClock = wallClock
        self.readPolicy = readPolicy
        self.readTimer = readTimer
        self.writeTimer = writeTimer
    }

    public func run<Value: Sendable>(in context: FrozenContext, deadline: MonotonicDeadline,
                                     work: @MainActor () async throws -> Value) async -> Outcome<Value> {
        let enabled: Bool
        do {
            try check(context, deadline: deadline)
            let live = try await readPolicy(context)
            try check(context, deadline: deadline)
            guard live.scope == context.scope, live.generations == context.generations,
                  live.configuration.scope.identity.installationID == installationID,
                  live.configuration.revision == context.configurationRevision else {
                throw Self.failure(.staleGeneration, context: context, phase: .validating)
            }
            enabled = live.configuration.isIdleTimeoutDisableEnabled
        } catch {
            return Outcome(result: .failure(Self.bound(error, context: context, phase: .validating)),
                           idleTimerFailure: nil, restorationFailure: nil)
        }

        var borrowed = false
        var preparationFailure: Failure?
        var cleanupFailure: Failure?
        if enabled {
            let wasRestoring = restoration != nil
            do {
                try borrow(context)
                borrowed = true
            } catch {
                preparationFailure = Self.bound(error, context: context, phase: .acquiring)
                if !wasRestoring { cleanupFailure = restoreIfIdle() }
            }
        }

        let result: Result<Value, Failure>
        do {
            try check(context, deadline: deadline)
            result = .success(try await work())
        } catch {
            result = .failure(Self.bound(error, context: context, phase: .observing))
        }

        if borrowed {
            borrowers -= 1
            cleanupFailure = restoreIfIdle()
        }
        return Outcome(result: result, idleTimerFailure: preparationFailure, restorationFailure: cleanupFailure)
    }

    /// The owner may retry an exact pending restore after an adapter error, without a new operation.
    public func retryRestoration() throws {
        guard borrowers == 0 else {
            throw Failure(classification: .init(domain: .system, code: .unavailable, phase: .cleaning,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: restoration?.operationID, scope: restoration?.scope)
        }
        if let failure = restoreIfIdle() { throw failure }
    }

    private func borrow(_ context: FrozenContext) throws {
        if borrowers == 0 {
            guard restoration == nil else { throw Self.failure(.unavailable, context: context, phase: .acquiring) }
            if try !readTimer() {
                restoration = Restoration(scope: context.scope, operationID: context.operationID)
                try writeTimer(true)
                guard try readTimer() else { throw Self.failure(.unavailable, context: context, phase: .acquiring) }
            }
        }
        borrowers += 1
    }

    private func restoreIfIdle() -> Failure? {
        guard borrowers == 0, let restoration else { return nil }
        let failure = FailureClassification(domain: .system, code: .unavailable, phase: .cleaning,
            retry: .safeRead, effectCertainty: .unknown, recoveryAction: .none)
        do {
            if try readTimer() {
                try writeTimer(false)
                guard try !readTimer() else {
                    return Failure(classification: failure, operationID: restoration.operationID, scope: restoration.scope)
                }
            }
            self.restoration = nil
            return nil
        } catch {
            let typed = Failure.normalized(error, as: failure, operationID: restoration.operationID, scope: restoration.scope)
            guard typed.scope.map({ $0 == restoration.scope }) ?? true,
                  typed.operationID.map({ $0 == restoration.operationID }) ?? true else {
                return Failure(classification: failure, operationID: restoration.operationID, scope: restoration.scope)
            }
            return Failure(classification: typed.classification, operationID: restoration.operationID,
                           scope: restoration.scope, backendCode: typed.backendCode)
        }
    }

    private func check(_ context: FrozenContext, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, context: context, phase: .validating) }
        guard context.scope.installationID == installationID else {
            throw Self.failure(.staleGeneration, context: context, phase: .validating)
        }
        if deadline.isExpired(at: clock.now()) || context.isExpired(at: wallClock()) {
            throw Self.failure(.deadlineExceeded, context: context, phase: .validating)
        }
    }

    private static func bound(_ error: any Error, context: FrozenContext, phase: FailurePhase) -> Failure {
        let normalized = Failure.normalized(error, as: failure(.unavailable, context: context, phase: phase).classification,
            operationID: context.operationID, scope: context.scope)
        guard normalized.operationID.map({ $0 == context.operationID }) ?? true,
              normalized.scope.map({ $0 == context.scope }) ?? true else {
            return failure(.staleGeneration, context: context, phase: phase)
        }
        return Failure(classification: normalized.classification, operationID: context.operationID,
                       attemptID: normalized.attemptID, scope: context.scope, backendCode: normalized.backendCode)
    }

    private static func failure(_ code: FailureCode, context: FrozenContext, phase: FailurePhase) -> Failure {
        let cancelled = code == .cancelled
        let timing = cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: timing ? .cancellation : .system, code: code, phase: phase,
            retry: .never, effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: context.operationID, scope: context.scope)
    }
}
