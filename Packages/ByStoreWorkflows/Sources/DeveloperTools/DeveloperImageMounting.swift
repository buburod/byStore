import ByStoreDomain
import Foundation

/// One M13 attempt. M08's stage owner retains the original leases through the
/// final service drain. This workflow never obtains raw image or signing bytes.
public actor DeveloperImageMounting {
    public struct Request: Equatable, Sendable, CustomDebugStringConvertible {
        public let plan: DeveloperImagePlan
        public let signature: DeveloperImageArtifact?
        public let nonceDigest: SHA256Digest?
        public let command: DeviceCommand
        public let lease: DeviceLease
        public let decision: DecisionRequest
        public let answer: DecisionAnswer

        /// Only DdiAcquisition can construct a stage. Its selection checks the
        /// authenticated OS-major, build and architecture mapping for all assets.
        public init(stage: DdiAcquisition.Staged, nonceDigest: SHA256Digest?, prior: DeviceExpectedPriorState,
                    lease: DeviceLease, decision: DecisionRequest, answer: DecisionAnswer) throws {
            let plan = stage.plan
            let target = plan.target.deviceID
            let context = plan.target.capabilityRequest.context
            if case let .present(revision, digest) = prior, revision == 0 || digest == nil {
                throw failure(.invalidInput, context)
            }
            switch plan.personalization {
            case .notRequired:
                guard stage.legacySignature != nil, nonceDigest == nil else { throw failure(.invalidInput, context) }
                command = .mountLegacyDeveloperImage(target: target, artifact: plan.image.reference.id, expectedPriorState: prior)
            case .required:
                guard let manifest = plan.manifestDigest, plan.trustcacheDigest != nil,
                      nonceDigest != nil, stage.legacySignature == nil else { throw failure(.invalidInput, context) }
                command = .mountPersonalizedDeveloperImage(target: target, artifact: plan.image.reference.id,
                    expectedPriorState: prior, manifestDigest: manifest.digest)
            }
            self.plan = plan
            self.signature = stage.legacySignature
            self.nonceDigest = nonceDigest
            self.lease = lease
            self.decision = decision
            self.answer = answer
        }

        public var debugDescription: String { "DeveloperImageRequest(<redacted>)" }
    }

    /// The authorized personalization service verifies and retains its protected
    /// response for this request. Only the exact binding and proof cross into M13.
    public struct Personalization: Sendable, CustomDebugStringConvertible {
        public let request: Request
        public let evidence: RedactedEvidence

        public init(request: Request, evidence: RedactedEvidence) {
            self.request = request
            self.evidence = evidence
        }

        public var debugDescription: String { "DeveloperImagePersonalization(<redacted>)" }
    }

    public enum Check: Sendable {
        case consumeApproval
        case revalidate
        case submitted(OperationEffect)
        case readback(EffectIntent)
    }

    public enum Outcome: Sendable, CustomDebugStringConvertible {
        case mounted(DeviceObservation)
        case reconciliationRequired(EffectIntent, DeviceObservation?, Failure)

        public var debugDescription: String { "DeveloperImageOutcome(<redacted>)" }
    }

    /// The owner compares the frozen decision with the issued request, consumes
    /// it atomically once, then checks the live peer, nonce, M08 holds and consent.
    /// Submission also requires the exact current M13 journal record.
    public typealias Authorize = @Sendable (Request, Check) async throws -> Request
    public typealias Personalize = @Sendable (Request) async throws -> Personalization
    /// The selected DEV-0039 adapter owns the service, prior-state query, fresh
    /// independent readback and native drain, including on cancellation.
    public typealias Mount = @Sendable (Request, Personalization?, OperationEffect) async throws -> DeviceObservation

    private enum State {
        case fresh, preparing, prepared(Personalization?), finished
    }

    private let request: Request
    private let authorize: Authorize
    private let personalize: Personalize
    private let perform: Mount
    private let clock: any MonotonicClock
    private var state = State.fresh
    private var context: DeviceRequestContext { request.plan.target.capabilityRequest.context }

    public init(request: Request, clock: any MonotonicClock, authorize: @escaping Authorize,
                personalize: @escaping Personalize, mount: @escaping Mount) {
        self.request = request
        self.clock = clock
        self.authorize = authorize
        self.personalize = personalize
        perform = mount
    }

    /// Preparation has no device effect and cannot establish a JIT session.
    public func prepare() async throws {
        guard case .fresh = state else { throw Self.failure(.staleGeneration, context) }
        state = .preparing
        do {
            try await check(.consumeApproval)
            var proof: Personalization?
            if request.plan.personalization == .required {
                let value = try await personalize(request)
                try await check(.revalidate)
                guard value.request == request, value.evidence.level == .cryptographicallyVerified,
                      let digest = value.evidence.expectedDigest, value.evidence.actualDigest == digest else {
                    throw Self.failure(.integrityFailure, context)
                }
                proof = value
            }
            state = .prepared(proof)
        } catch {
            state = .finished
            throw Self.failure(code(error), context)
        }
    }

    public func mount(_ submitted: OperationEffect) async throws -> Outcome {
        guard case .prepared(let proof) = state else { throw Self.failure(.staleGeneration, context) }
        state = .finished
        let intent = submitted.intent
        do {
            guard submitted.status == .submitted, intent.deadline.instant <= request.decision.deadline.instant else {
                throw Self.failure(.invalidInput, context)
            }
            try await check(.submitted(submitted))
        } catch { throw Self.failure(code(error), context) }

        var observed: DeviceObservation?
        do {
            let response = try await perform(request, proof, submitted)
            try response.validate(for: intent, currentScope: context.scope, currentGenerations: context.generations)
            guard case .effect(let receipt) = response.result,
                  receipt.serviceGeneration == request.lease.serviceGeneration,
                  receipt.evidence.expectedDigest == request.plan.imageDigest.digest else {
                throw Self.failure(.integrityFailure, context)
            }
            observed = response
            try await check(.readback(intent))
            guard response.evidence == .readBackVerified, receipt.certainty == .confirmed,
                  receipt.evidence.level == .independentlyObserved,
                  receipt.evidence.actualDigest == request.plan.imageDigest.digest else {
                throw Self.failure(receipt.certainty == .partial ? .partialEffect : .unknownOutcome, context)
            }
            return .mounted(response)
        } catch {
            return .reconciliationRequired(intent, observed, Self.failure(code(error, default: .unknownOutcome), context,
                                                                          dispatched: true))
        }
    }

    private func check(_ step: Check) async throws {
        try validate(step)
        guard try await authorize(request, step) == request else { throw Self.failure(.staleGeneration, context) }
        try validate(step)
    }

    private func validate(_ step: Check) throws {
        let now = clock.now()
        if Task.isCancelled { throw CancellationError() }
        guard !request.decision.deadline.isExpired(at: now) else { throw Self.failure(.deadlineExceeded, context) }
        let decisionContext = DecisionValidationContext(operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations)
        guard request.decision.deadline.instant <= context.deadline.instant,
              (try? request.decision.validate(request.answer, in: decisionContext, at: now)) == .approve else {
            throw Self.failure(.userRejected, context)
        }
        guard context.generations.pairing != nil, context.operation.requestID != nil else {
            throw Self.failure(.unavailable, context)
        }
        try request.plan.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
        try request.lease.validate(target: request.plan.target.deviceID, capability: request.command.requiredCapability,
            operation: context.operation, scope: context.scope, generations: context.generations, at: now)
        let intent: EffectIntent
        switch step {
        case .submitted(let effect): intent = effect.intent
        case .readback(let effect): intent = effect
        case .consumeApproval, .revalidate: return
        }
        guard !intent.deadline.isExpired(at: now) else { throw Self.failure(.deadlineExceeded, context) }
        if case .submitted = step {
            try request.command.validate(lease: request.lease, effect: intent, currentScope: context.scope,
                                         currentGenerations: context.generations, at: now)
        }
    }

    private func code(_ error: Error, default fallback: FailureCode = .unavailable) -> FailureCode {
        (error as? Failure)?.code ?? (error is CancellationError ? .cancelled : fallback)
    }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext, dispatched: Bool = false) -> Failure {
        let domain: FailureDomain = code == .userRejected ? .authorization :
            code == .deadlineExceeded || code == .cancelled ? .cancellation : .device
        return Failure(classification: .init(domain: domain, code: code, phase: dispatched ? .submitted : .validating,
            retry: dispatched ? .afterReconciliation : .never,
            effectCertainty: dispatched ? (code == .partialEffect ? .partial : .unknown) : .unavailable,
            recoveryAction: dispatched ? .reconcileEffect : .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }
}
