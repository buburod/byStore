import ByStoreDomain
import Foundation

/// M13 selects a supported developer protocol for one foreground request.
/// The injected attempt uses the existing direct owner and M14 restoration.
public actor JitProtocolSelection {
    public struct Selection: Equatable, Sendable, CustomDebugStringConvertible {
        public let request: JITRequest
        public let entry: DeviceCommand
        public let detach: DeviceCommand
        public var debugDescription: String { "JitProtocolSelection.Selection(<redacted>)" }

        fileprivate init(_ request: JITRequest) {
            self.request = request
            let app = request.application.key
            let process = request.process
            entry = request.protocolKind == .lockdown
                ? .launchDebug(application: app, processGeneration: process.deviceGeneration)
                : .attachDebug(application: app, processID: process.processID, processGeneration: process.deviceGeneration)
            detach = .detachDebug(application: app, processID: process.processID, processGeneration: process.deviceGeneration)
        }
    }

    /// The attempt owner retains its journal. A retry needs a failed outcome
    /// with no uncertain effects, and independently confirmed detach if sent.
    public struct Attempt: Sendable, CustomDebugStringConvertible {
        public let request: JITRequest
        public let snapshot: OperationSnapshot
        public let observation: JITObservation?
        public let cleanupFailure: Failure?
        public init(request: JITRequest, snapshot: OperationSnapshot, observation: JITObservation?, cleanupFailure: Failure? = nil) {
            self.request = request
            self.snapshot = snapshot
            self.observation = observation
            self.cleanupFailure = cleanupFailure
        }
        public var debugDescription: String { "JitProtocolSelection.Attempt(<redacted>)" }
    }

    private let expected: JITRequest
    private let clock: any MonotonicClock
    private let current: @Sendable () async throws -> JITRequest
    private let prerequisites: @Sendable (JITRequest) async throws -> DeveloperPrerequisites
    private let attempt: @Sendable (Selection, Int) async throws -> Attempt
    private let restore: @Sendable (JITRequest) async throws -> Void
    private var started = false
    public private(set) var lastAttempt: Attempt?
    public private(set) var restorationFailure: Failure?

    public init(request: JITRequest, clock: any MonotonicClock,
                current: @escaping @Sendable () async throws -> JITRequest,
                prerequisites: @escaping @Sendable (JITRequest) async throws -> DeveloperPrerequisites,
                attempt: @escaping @Sendable (Selection, Int) async throws -> Attempt,
                restore: @escaping @Sendable (JITRequest) async throws -> Void) {
        expected = request
        self.clock = clock
        self.current = current
        self.prerequisites = prerequisites
        self.attempt = attempt
        self.restore = restore
    }

    public func select() async throws -> Selection {
        try await check()
        let facts: DeveloperPrerequisites
        do { facts = try await prerequisites(expected) }
        catch { throw normalized(error) }
        try await check()
        try facts.validate(for: expected, currentScope: expected.context.scope,
                           currentGenerations: expected.context.generations, currentProcess: expected.process,
                           currentServices: expected.requiredServices, at: clock.now())
        try facts.requireReadyForSubmission(at: clock.now())
        return Selection(expected)
    }

    public func execute() async throws -> Attempt {
        guard !started else { throw failure(.unavailable) }
        started = true
        var attempted = Set<OperationIdentity>()
        for index in 1...3 {
            let selected = try await select()
            let prior = lastAttempt
            let result: Attempt
            do { result = try await attempt(selected, index) }
            catch {
                let primary = normalized(error)
                await restoreAfterFailure()
                throw primary
            }
            lastAttempt = result
            do { try await restore(expected) }
            catch {
                let cleanup = normalized(error)
                restorationFailure = cleanup
                // The original failed device outcome remains the primary error.
                throw result.snapshot.failure ?? cleanup
            }
            try await check()
            try validate(result)
            if let prior {
                let initial = try OperationReducer().makeRetry(of: prior.snapshot, using: result.snapshot.plan,
                    attemptID: result.snapshot.attemptID)
                guard result.snapshot.retryOf == initial.retryOf else { throw failure(.staleGeneration) }
            } else {
                guard result.request.context.operation == expected.context.operation,
                      result.snapshot.retryOf == nil else { throw failure(.staleGeneration) }
            }
            guard attempted.insert(result.request.context.operation).inserted else { throw failure(.conflictingIdentity) }
            if let cleanup = result.cleanupFailure { throw cleanup }
            if result.snapshot.state == .succeeded {
                guard verifiedDetach(result), let observation = result.observation,
                      observation.request == result.request,
                      case .independentlyVerified = observation.state else { throw failure(.unknownOutcome, uncertain: true) }
                try observation.validate(for: result.request, currentScope: expected.context.scope,
                    currentGenerations: expected.context.generations, currentProcess: expected.process,
                    currentServices: expected.requiredServices,
                    currentSessionGeneration: observation.sessionGeneration, at: clock.now())
                guard observation.observedAt <= clock.now() else { throw failure(.staleGeneration) }
                return result
            }
            guard retryPermitted(result, index: index) else {
                throw result.snapshot.failure ?? failure(.unknownOutcome, uncertain: true)
            }
        }
        throw failure(.unavailable)
    }

    private func validate(_ result: Attempt) throws {
        let request = result.request
        let snapshot = result.snapshot
        guard request.context.scope == expected.context.scope, request.context.generations == expected.context.generations,
              request.context.deadline == expected.context.deadline, request.application == expected.application,
              request.process == expected.process, request.protocolKind == expected.protocolKind,
              request.capabilityRequest.key == expected.capabilityRequest.key,
              request.requiredServices == expected.requiredServices, request.executionPath == .direct,
              request.interactionPolicy == .foreground,
              snapshot.plan.kind == .jit, snapshot.operationID == request.context.operation.operationID,
              snapshot.attemptID == request.context.operation.attemptID,
              snapshot.plan.requestID == request.requestID, snapshot.scope == request.context.scope,
              snapshot.generations == request.context.generations, snapshot.plan.deadline == request.context.deadline else {
            throw failure(.staleGeneration)
        }
    }

    private func retryPermitted(_ result: Attempt, index: Int) -> Bool {
        let snapshot = result.snapshot
        guard index < 3, snapshot.state == .failed, !snapshot.cancellationRequested,
              !snapshot.hasUnresolvedEffects, let issue = snapshot.failure,
              [.transportFailure, .backendFailure, .unavailable].contains(issue.code),
              [.safeRead, .newAttempt].contains(issue.retry), issue.effectCertainty == .unavailable else { return false }
        let sent = snapshot.effects.filter { $0.status != .intended }
        guard !sent.isEmpty else { return true }
        return verifiedDetach(result)
    }

    private func verifiedDetach(_ result: Attempt) -> Bool {
        let request = result.request
        let sent = result.snapshot.effects.filter { $0.status != .intended }
        let subjects = Selection(request).detach.subjectIDs
        return sent.count == 2 && sent.allSatisfy {
            $0.intent.kind == .other && $0.intent.requiresObservation
                && $0.intent.subjectIDs == subjects && $0.status == .observed && $0.certainty == .confirmed
                && $0.receipt?.serviceGeneration == $0.observation?.serviceGeneration
                && $0.receipt?.serviceGeneration?.serviceID == request.capabilityRequest.key.service
                && $0.receipt?.evidence.level == .independentlyObserved
                && $0.observation?.evidence.level == .independentlyObserved
        }
    }

    private func restoreAfterFailure() async {
        do { try await restore(expected) }
        catch { restorationFailure = normalized(error) }
    }

    private func check() async throws {
        guard expected.executionPath == .direct, let id = expected.requestID else { throw failure(.invalidInput) }
        do {
            let live = try await current()
            guard live == expected else { throw failure(.staleGeneration) }
            try expected.validateForSubmission(idempotencyKey: id, currentScope: live.context.scope,
                currentGenerations: live.context.generations, currentProcess: live.process,
                currentServices: live.requiredServices, at: clock.now())
        } catch { throw normalized(error) }
    }

    private func normalized(_ error: Error) -> Failure {
        error as? Failure ?? failure(error is CancellationError ? .cancelled : .backendFailure)
    }

    private func failure(_ code: FailureCode, uncertain: Bool = false) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .device,
            code: code, phase: .observing, retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: expected.context.operation.operationID, attemptID: expected.context.operation.attemptID,
            scope: expected.context.scope)
    }
}
