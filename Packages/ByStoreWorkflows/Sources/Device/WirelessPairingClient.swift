import ByStoreDomain
import Foundation

/// Independent facts supplied by the selected M10 owner. A discovery advertisement supplies
/// an endpoint for review. The owner corroborates its binding before presenting consent or PIN.
public struct WirelessPairingAdmission: Hashable, Sendable, CustomDebugStringConvertible {
    public let scope: Scope
    public let generations: ContextGenerations
    public let candidate: DeviceCandidate
    public let peer: PairingPeerBinding
    public let capability: CapabilitySnapshot
    public let platformSupportsActivePairing: Bool

    public init(scope: Scope, generations: ContextGenerations, candidate: DeviceCandidate, peer: PairingPeerBinding,
                capability: CapabilitySnapshot, platformSupportsActivePairing: Bool) {
        self.scope = scope
        self.generations = generations
        self.candidate = candidate
        self.peer = peer
        self.capability = capability
        self.platformSupportsActivePairing = platformSupportsActivePairing
    }

    public var debugDescription: String { "WirelessPairingAdmission(<redacted>)" }
}

/// The record is durably staged. PIN cleanup remains independent of that successful write.
public struct WirelessPairingClientResult: Sendable, CustomDebugStringConvertible {
    public let record: PairingRecordRef
    public let cleanupFailure: Failure?
    public var debugDescription: String { "WirelessPairingClientResult(<redacted>)" }
}

/// Scoped active client. The injected M10 gateway owns dispatch admission, the native lane,
/// exact peer proof and protected candidate persistence before returning a record.
public actor WirelessPairingClient {
    public typealias Observe = @Sendable (PairingRequest, CapabilityRequest) async throws -> WirelessPairingAdmission
    public typealias Pair = @Sendable (PairingRequest, any DecisionPort, any PairingPINPort) async throws -> PairingRecordRef
    public typealias DiscardPIN = @Sendable (SecretInput, DeviceRequestContext) async throws -> Void
    public typealias Discover = @Sendable (DiscoveryRequest) async throws -> AsyncThrowingStream<DeviceCandidate, Error>

    private let discoverCandidates: Discover
    private let observe: Observe
    private let pair: Pair
    private let discardPIN: DiscardPIN
    private let clock: any MonotonicClock
    private var running = false

    public init(clock: any MonotonicClock, discover: @escaping Discover, observe: @escaping Observe,
                pair: @escaping Pair, discardPIN: @escaping DiscardPIN) {
        self.clock = clock
        discoverCandidates = discover
        self.observe = observe
        self.pair = pair
        self.discardPIN = discardPIN
    }

    /// The M10 discovery port owns cancellation and bounded delivery. Configured fallback
    /// remains an explicit target choice and must pass the same owner admission as a discovered target.
    public func discover(_ request: DiscoveryRequest) async throws -> AsyncThrowingStream<DeviceCandidate, Error> {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        guard request.protocols == [.remotePairing], !request.routeKinds.contains(.usb) else {
            throw WirelessPairingFailure.make(.invalidInput, context)
        }
        let source: AsyncThrowingStream<DeviceCandidate, Error>
        do { source = try await discoverCandidates(request) }
        catch let failure as Failure { throw failure }
        catch { throw WirelessPairingFailure.make(error is CancellationError ? .cancelled : .unavailable, context) }
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let clock = self.clock
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(request.maximumCandidates)) { continuation in
            let consumer = Task {
                var delivered: Set<UUID> = []
                do {
                    var scanned = 0
                    for try await candidate in source {
                        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
                        scanned += 1
                        if request.routeKinds.contains(candidate.route), candidate.protocols.contains(.remotePairing),
                           delivered.insert(candidate.id).inserted {
                            continuation.yield(candidate)
                        }
                        if scanned == request.maximumCandidates { break }
                    }
                    continuation.finish()
                } catch let failure as Failure {
                    continuation.finish(throwing: failure)
                } catch {
                    continuation.finish(throwing: WirelessPairingFailure.make(error is CancellationError ? .cancelled : .unavailable, context))
                }
            }
            continuation.onTermination = { _ in consumer.cancel() }
        }
    }

    public func run(_ request: PairingRequest, capability: CapabilityRequest, decisions: any DecisionPort,
                    pins: any PairingPINPort) async throws -> WirelessPairingClientResult {
        let context = request.context
        guard request.role == .active, request.protocolKind == .remotePairing,
              request.candidate.route != .usb, capability.capability == .pairActive,
              capability.context == context, capability.target == request.expectedDevice,
              capability.key.route == request.candidate.route, capability.key.protocolKind == request.protocolKind,
              try SettingScope(identity: context.scope).kind == .device else {
            throw WirelessPairingFailure.make(.invalidInput, context)
        }
        guard !running else { throw WirelessPairingFailure.make(.unavailable, context) }
        running = true
        defer { running = false }

        let refresh = observe
        let admitted = try await Self.check(request, capability: capability, observe: refresh, clock: clock)
        let clock = self.clock
        let exchange = WirelessPairingExchange(request: request, expectedPeer: admitted.peer, clock: clock,
            decisions: decisions, pins: pins, discardPIN: discardPIN) {
                try await Self.check(request, capability: capability, observe: refresh, clock: clock)
            }
        let result: Result<PairingRecordRef, Failure>
        do {
            let returned = try await pair(request, exchange, exchange)
            guard await exchange.completed, returned.peer == admitted.peer,
                  returned.status == .unverified,
                  (try? returned.validate(expectedDevice: request.expectedDevice, currentScope: context.scope,
                                          currentGenerations: context.generations)) != nil else {
                throw WirelessPairingFailure.make(.unknownOutcome, context)
            }
            result = .success(returned)
        } catch let failure as Failure where
            failure.operationID == context.operation.operationID &&
            failure.attemptID == context.operation.attemptID && failure.scope == context.scope &&
            failure.effectCertainty != .confirmed {
            result = .failure(failure)
        } catch {
            result = .failure(WirelessPairingFailure.make(.unknownOutcome, context))
        }

        // The authorized gateway returns after its native borrowers drain. The PIN slot has
        // a separate owner cleanup, which runs even when the observer was cancelled.
        let cleanup = await exchange.close()
        return try WirelessPairingClientResult(record: result.get(), cleanupFailure: cleanup)
    }

    private static func check(_ request: PairingRequest, capability: CapabilityRequest,
                              observe: Observe, clock: any MonotonicClock) async throws -> WirelessPairingAdmission {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let evidence: WirelessPairingAdmission
        do { evidence = try await observe(request, capability) }
        catch let failure as Failure { throw failure }
        catch { throw WirelessPairingFailure.make(error is CancellationError ? .cancelled : .unavailable, context) }

        let now = clock.now()
        try evidence.capability.validate(for: capability, currentScope: evidence.scope,
                                         currentGenerations: evidence.generations, at: now)
        guard evidence.candidate == request.candidate, evidence.peer.deviceID == request.expectedDevice,
              evidence.peer.protocolKind == request.protocolKind,
              evidence.capability.observedAt <= now else { throw WirelessPairingFailure.make(.staleGeneration, context) }
        guard evidence.platformSupportsActivePairing, case .qualified = evidence.capability.status else {
            throw WirelessPairingFailure.make(.unavailable, context)
        }
        return evidence
    }
}

/// One consent and any required protected input for the exact prepared pairing request.
actor WirelessPairingExchange: DecisionPort, PairingPINPort {
    private let pairing: PairingRequest
    private let expectedPeer: PairingPeerBinding
    private let requiresPINInput: Bool
    private let clock: any MonotonicClock
    private let decisions: any DecisionPort
    private let pins: any PairingPINPort
    private let discardPIN: WirelessPairingClient.DiscardPIN
    private let refresh: @Sendable () async throws -> WirelessPairingAdmission
    private var consentRequested = false
    private var approved = false
    private var pinRequested = false
    private var input: (SecretInput, DeviceRequestContext)?
    private var closed = false

    init(request: PairingRequest, expectedPeer: PairingPeerBinding, clock: any MonotonicClock,
         decisions: any DecisionPort, pins: any PairingPINPort, discardPIN: @escaping WirelessPairingClient.DiscardPIN,
         requiresPINInput: Bool = true, refresh: @escaping @Sendable () async throws -> WirelessPairingAdmission) {
        pairing = request
        self.expectedPeer = expectedPeer
        self.requiresPINInput = requiresPINInput
        self.clock = clock
        self.decisions = decisions
        self.pins = pins
        self.discardPIN = discardPIN
        self.refresh = refresh
    }

    var completed: Bool { approved && (!requiresPINInput || input != nil) && !closed }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        let context = pairing.context
        guard !closed, !consentRequested, request == pairing.decision, interaction == .foreground else {
            throw WirelessPairingFailure.make(.userRejected, context)
        }
        consentRequested = true
        _ = try await currentPeer()
        let answer: DecisionAnswer
        do { answer = try await decisions.request(request, interaction: interaction) }
        catch let failure as Failure { throw failure }
        catch { throw WirelessPairingFailure.make(error is CancellationError ? .cancelled : .unavailable, context) }
        let current = try await currentPeer()
        let live = DecisionValidationContext(operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: current.generations)
        do {
            try pairing.validateConsent(answer, in: live, currentScope: current.scope,
                                        currentGenerations: current.generations, at: clock.now())
        } catch let error as DecisionValidationError {
            let code: FailureCode = switch error {
            case .expired: .deadlineExceeded
            case .choiceNotOffered: .userRejected
            case .alreadyConsumed, .requestMismatch, .operationMismatch, .attemptMismatch, .generationMismatch:
                .staleGeneration
            }
            throw WirelessPairingFailure.make(code, context)
        }
        approved = true
        return answer
    }

    func requestPIN(for challenge: PairingPINChallenge) async throws -> SecretInput {
        let parent = pairing.context
        let context = challenge.context
        guard requiresPINInput, approved, !closed, !pinRequested, challenge.peer == expectedPeer,
              context.operation == parent.operation, context.scope == parent.scope,
              context.generations == parent.generations, context.deadline.instant <= parent.deadline.instant else {
            throw WirelessPairingFailure.make(.staleGeneration, parent)
        }
        pinRequested = true
        let current = try await currentPeer()
        try context.validate(currentScope: current.scope, currentGenerations: current.generations, at: clock.now())
        let candidate: SecretInput
        do { candidate = try await pins.requestPIN(for: challenge) }
        catch let failure as Failure { throw failure }
        catch { throw WirelessPairingFailure.make(error is CancellationError ? .cancelled : .unavailable, context) }
        do {
            let current = try await currentPeer()
            do {
                try challenge.validate(candidate, currentPeer: current.peer, currentScope: current.scope,
                                       currentGenerations: current.generations, at: clock.now())
            } catch let failure as Failure {
                // Pure input validation precedes any claim. Its unscoped diagnostics belong to this request.
                throw Failure(classification: failure.classification, operationID: context.operation.operationID,
                              attemptID: context.operation.attemptID, scope: context.scope, backendCode: failure.backendCode)
            }
            input = (candidate, context)
            return candidate
        } catch {
            if owns(candidate, context: context) { _ = await discard(candidate, context: context) }
            throw error
        }
    }

    func close() async -> Failure? {
        closed = true
        guard let (input, context) = input else { return nil }
        self.input = nil
        return await discard(input, context: context)
    }

    private func currentPeer() async throws -> WirelessPairingAdmission {
        guard !closed else { throw WirelessPairingFailure.make(.cancelled, pairing.context) }
        let current = try await refresh()
        guard !closed, current.peer == expectedPeer else {
            throw WirelessPairingFailure.make(.staleGeneration, pairing.context)
        }
        return current
    }

    private func owns(_ input: SecretInput, context: DeviceRequestContext) -> Bool {
        input.operation == context.operation && input.scope == context.scope && input.generations == context.generations
            && input.issuer == .appPresentation && input.intendedConsumer == .pairing && input.purpose == .pairingChallenge
    }

    private func discard(_ input: SecretInput, context: DeviceRequestContext) async -> Failure? {
        let discard = discardPIN
        return await Task.detached {
            do {
                try await discard(input, context)
                return nil
            } catch {
                return WirelessPairingFailure.make(.unavailable, context, phase: .cleaning)
            }
        }.value
    }
}

enum WirelessPairingFailure {
    static func make(_ code: FailureCode, _ context: DeviceRequestContext, phase: FailurePhase? = nil) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        return Failure(classification: FailureClassification(domain: cancelled ? .cancellation : .device,
            code: code, phase: phase ?? (unknown ? .committing : .validating), retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : (cancelled ? .cancelled : .unavailable),
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
