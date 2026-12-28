import ByStoreDomain

/// M15 obtains a fresh OS decision. The foreground scene owns one-use user actions.
public actor NotificationAuthorization {
    public struct Current: Sendable {
        public let context: NotificationContext
        public let foreground: Bool

        public init(context: NotificationContext, foreground: Bool) {
            self.context = context
            self.foreground = foreground
        }
    }

    public typealias ReadCurrent = @Sendable (NotificationContext) async throws -> Current
    public typealias ConsumeAction = @Sendable (RequestID, AuthorizationRequest) async throws -> Bool
    public typealias ReadPermission = @Sendable (AuthorizationRequest) async throws -> AuthorizationObservation

    private let clock: any MonotonicClock
    private let readCurrent: ReadCurrent
    private let consume: ConsumeAction
    private let observe: ReadPermission
    private let prompt: ReadPermission
    private var prompting = false

    public init(clock: any MonotonicClock, readCurrent: @escaping ReadCurrent,
                consumeForegroundAction: @escaping ConsumeAction, observe: @escaping ReadPermission,
                prompt: @escaping ReadPermission) {
        self.clock = clock
        self.readCurrent = readCurrent
        consume = consumeForegroundAction
        self.observe = observe
        self.prompt = prompt
    }

    public func authorization(_ request: AuthorizationRequest) async throws -> AuthorizationObservation {
        let baseline = try await validateCurrent(request)
        switch request.mode {
        case .observeCurrent:
            let started = clock.now()
            let observed: AuthorizationObservation
            do {
                observed = try await observe(request)
            } catch {
                try request.validate(currentContext: baseline.context, at: clock.now())
                throw Self.readFailure(error, request: request)
            }
            let current = try await validateCurrent(request)
            try validateObservation(observed, request: request, current: current, started: started)
            return observed

        case .requestAfterUserAction(let action):
            guard baseline.foreground else { throw Self.failure(.userRejected, request: request) }
            guard !prompting else { throw Self.failure(.unavailable, request: request) }
            prompting = true
            defer { prompting = false }

            let admitted: Bool
            do {
                admitted = try await consume(action, request)
            } catch {
                try request.validate(currentContext: baseline.context, at: clock.now())
                throw Self.readFailure(error, request: request)
            }
            let beforePrompt = try await validateCurrent(request)
            guard admitted, beforePrompt.foreground else { throw Self.failure(.userRejected, request: request) }
            let started = clock.now()

            // The OS owns any decision after submission. Losing a reply cannot authorize
            // reinvoking the prompt. Recovery uses a new read-only observation.
            do {
                let observed = try await prompt(request)
                let current = try await validateCurrent(request)
                try validateObservation(observed, request: request, current: current, started: started)
                return observed
            } catch {
                throw Self.boundedPromptFailure(error, request: request)
            }
        }
    }

    private func validateCurrent(_ request: AuthorizationRequest) async throws -> Current {
        try request.validate(currentContext: request.context, at: clock.now())
        let current: Current
        do {
            current = try await readCurrent(request.context)
        } catch {
            try request.validate(currentContext: request.context, at: clock.now())
            throw Self.readFailure(error, request: request)
        }
        try request.validate(currentContext: current.context, at: clock.now())
        return current
    }

    private func validateObservation(_ observed: AuthorizationObservation, request: AuthorizationRequest,
                                     current: Current, started: MonotonicInstant) throws {
        try observed.validate(for: request, currentContext: current.context, at: clock.now())
        guard observed.observedAt >= started else { throw Self.failure(.staleGeneration, request: request) }
    }

    private static func readFailure(_ error: any Error, request: AuthorizationRequest) -> Failure {
        if let failure = error as? Failure {
            guard failure.scope == nil || failure.scope == request.context.scope else {
                return Self.failure(.staleGeneration, request: request)
            }
            return failure
        }
        return Failure.normalized(error, as: .init(domain: .authorization, code: .unavailable, phase: .observing,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability),
            scope: request.context.scope)
    }

    private static func failure(_ code: FailureCode, request: AuthorizationRequest) -> Failure {
        Failure(classification: .init(domain: .authorization, code: code, phase: .validating,
            retry: .userAction, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability),
            scope: request.context.scope)
    }

    private static func boundedPromptFailure(_ error: any Error, request: AuthorizationRequest) -> Failure {
        let category = (error as? Failure)?.code
        let code: FailureCode
        switch category {
        case .cancelled, .deadlineExceeded, .staleGeneration: code = category ?? .unknownOutcome
        default: code = error is CancellationError ? .cancelled : .unknownOutcome
        }
        return Failure(classification: .init(domain: .authorization, code: code, phase: .submitted,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
            scope: request.context.scope)
    }
}
