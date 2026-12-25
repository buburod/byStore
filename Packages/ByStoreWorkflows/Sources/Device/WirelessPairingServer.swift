import ByStoreDomain
import Foundation

/// A passive listener has an installation and interface before it has a peer.
public struct WirelessPairingListenerRequest: Hashable, Sendable, CustomDebugStringConvertible {
    public let context: DeviceRequestContext
    public let interface: M10ServerInterfaceID
    public let key: CapabilityKey
    public let configurationRevision: ConfigurationRevision

    public init(context: DeviceRequestContext, interface: M10ServerInterfaceID, key: CapabilityKey,
                configurationRevision: ConfigurationRevision) throws {
        guard context.scope == (try Scope(installationID: context.scope.installationID)),
              context.generations == ContextGenerations(),
              key.protocolKind == .remotePairing, key.route != .usb else {
            throw WirelessPairingFailure.make(.invalidInput, context)
        }
        self.context = context
        self.interface = interface
        self.key = key
        self.configurationRevision = configurationRevision
    }

    public var debugDescription: String { "WirelessPairingListenerRequest(<redacted>)" }
}

/// Current qualification for this exact interface, configuration and artifact, from M10.
public struct WirelessPairingListenerAdmission: Sendable, CustomDebugStringConvertible {
    public let request: WirelessPairingListenerRequest
    public let status: CapabilityStatus
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    public init(request: WirelessPairingListenerRequest, status: CapabilityStatus,
                observedAt: MonotonicInstant, expiresAt: MonotonicInstant) {
        self.request = request
        self.status = status
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public var debugDescription: String { "WirelessPairingListenerAdmission(<redacted>)" }
}

/// An observed candidate still requires independent peer verification.
public struct WirelessPairingListenerObservation: Hashable, Sendable, CustomDebugStringConvertible {
    public let listener: WirelessPairingListenerRequest
    public let receivingInterface: M10ServerInterfaceID
    public let candidate: DeviceCandidate

    public init(listener: WirelessPairingListenerRequest, receivingInterface: M10ServerInterfaceID, candidate: DeviceCandidate) {
        self.listener = listener
        self.receivingInterface = receivingInterface
        self.candidate = candidate
    }

    public var debugDescription: String { "WirelessPairingListenerObservation(<redacted>)" }
}

public enum WirelessPairingListenerPINSource: Hashable, Sendable {
    case protectedInput
    case protectedListenerSession
}

/// M10 alone binds the observed candidate to the device and supplies current consent and trust context.
public struct WirelessPairingListenerPeer: Sendable, CustomDebugStringConvertible {
    public let pairing: PairingRequest
    public let admission: WirelessPairingAdmission
    public let pinSource: WirelessPairingListenerPINSource

    public init(pairing: PairingRequest, admission: WirelessPairingAdmission, pinSource: WirelessPairingListenerPINSource) {
        self.pairing = pairing
        self.admission = admission
        self.pinSource = pinSource
    }

    public var debugDescription: String { "WirelessPairingListenerPeer(<redacted>)" }
}

/// A verified receipt for a staged candidate. A cleanup problem does not change that result.
public struct WirelessPairingServerResult: Sendable, CustomDebugStringConvertible {
    public let record: PairingRecordRef
    public let cleanupFailure: Failure?
    public var debugDescription: String { "WirelessPairingServerResult(<redacted>)" }
}

/// The exact original M10 readback, after native drain. Only the owner can settle a pending effect.
public struct WirelessPairingListenerReadback: Sendable, CustomDebugStringConvertible {
    public enum Outcome: Sendable {
        case noCommit
        case staged(PairingRecordRef)
    }

    public let listener: WirelessPairingListenerRequest
    public let context: DeviceRequestContext
    public let outcome: Outcome

    public init(listener: WirelessPairingListenerRequest, context: DeviceRequestContext, outcome: Outcome) {
        self.listener = listener
        self.context = context
        self.outcome = outcome
    }

    public var debugDescription: String { "WirelessPairingListenerReadback(<redacted>)" }
}

public actor WirelessPairingServer {
    public typealias Admit = @Sendable (WirelessPairingListenerRequest) async throws -> WirelessPairingListenerAdmission

    /// Enters the scoped native listener and waits for one attributed candidate.
    public typealias Listen = @Sendable (WirelessPairingListenerRequest) async throws -> WirelessPairingListenerObservation
    public typealias IdentifyPeer = @Sendable (WirelessPairingListenerObservation) async throws -> WirelessPairingListenerPeer
    public typealias Pair = @Sendable (WirelessPairingListenerRequest, PairingRequest, any DecisionPort,
                                      any PairingPINPort) async throws -> PairingRecordRef

    /// Revokes the original listener even if called while start is pending. The owner wakes its
    /// waiting reads and returns only once native callbacks and borrowers have drained.
    /// A failed drain retains the original lifetime. Repeating this exact cleanup is permitted.
    public typealias StopAndDrain = @Sendable (WirelessPairingListenerRequest) async throws -> Void
    public typealias Reconcile = @Sendable (WirelessPairingListenerRequest, DeviceRequestContext)
        async throws -> WirelessPairingListenerReadback
    public typealias Sleep = @Sendable (UInt64) async throws -> Void

    private let dependencies: WirelessPairingListenerDependencies
    private var active: WirelessPairingListener?

    public init(clock: any MonotonicClock, admit: @escaping Admit, listen: @escaping Listen,
                identifyPeer: @escaping IdentifyPeer, pair: @escaping Pair, stopAndDrain: @escaping StopAndDrain,
                discardPIN: @escaping WirelessPairingClient.DiscardPIN, reconcile: @escaping Reconcile,
                sleep: @escaping Sleep = { try await Task.sleep(nanoseconds: $0) }) {
        dependencies = .init(clock: clock, admit: admit, listen: listen, identifyPeer: identifyPeer,
                             pair: pair, stopAndDrain: stopAndDrain, discardPIN: discardPIN,
                             reconcile: reconcile, sleep: sleep)
    }

    public func run(_ request: WirelessPairingListenerRequest, decisions: any DecisionPort,
                    pins: any PairingPINPort) async throws -> WirelessPairingServerResult {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
                             at: dependencies.clock.now())
        guard active == nil else { throw WirelessPairingFailure.make(.unavailable, context) }
        let listener = WirelessPairingListener(request: request, dependencies: dependencies)
        active = listener
        let (result, cleanup) = await withTaskCancellationHandler {
            await listener.run(decisions: decisions, pins: pins)
        } onCancel: {
            Task { await listener.revoke(.cancelled) }
        }
        if await listener.canRelease, active === listener { active = nil }
        return try WirelessPairingServerResult(record: result.get(), cleanupFailure: cleanup.failure)
    }

    /// Stop is bound to the exact original pre-peer request. A later call can retry its failed drain.
    public func stop(_ request: WirelessPairingListenerRequest) async throws {
        guard let listener = active, listener.request == request else {
            throw WirelessPairingFailure.make(.staleGeneration, request.context)
        }
        let cleanup = await listener.stop()
        if await listener.canRelease, active === listener { active = nil }
        if let failure = cleanup.failure { throw failure }
    }

    /// Settle the original uncertain attempt through M10 without dispatching pairing again.
    public func reconcile(_ request: WirelessPairingListenerRequest) async throws -> WirelessPairingListenerReadback.Outcome {
        guard let listener = active, listener.request == request else {
            throw WirelessPairingFailure.make(.staleGeneration, request.context)
        }
        let outcome = try await listener.reconcile()
        if await listener.canRelease, active === listener { active = nil }
        return outcome
    }
}

private struct WirelessPairingListenerDependencies: Sendable {
    let clock: any MonotonicClock
    let admit: WirelessPairingServer.Admit
    let listen: WirelessPairingServer.Listen
    let identifyPeer: WirelessPairingServer.IdentifyPeer
    let pair: WirelessPairingServer.Pair
    let stopAndDrain: WirelessPairingServer.StopAndDrain
    let discardPIN: WirelessPairingClient.DiscardPIN
    let reconcile: WirelessPairingServer.Reconcile
    let sleep: WirelessPairingServer.Sleep
}

private struct WirelessPairingListenerCleanup: Sendable {
    let drained: Bool
    let failure: Failure?
}

private actor WirelessPairingListener {
    private typealias Outcome = Result<PairingRecordRef, Failure>
    private enum Closing {
        case pending(UUID, Task<WirelessPairingListenerCleanup, Never>)
        case finished(WirelessPairingListenerCleanup)
    }

    let request: WirelessPairingListenerRequest
    private let dependencies: WirelessPairingListenerDependencies
    private var worker: Task<Outcome, Never>?
    private var exchange: WirelessPairingExchange?
    private var gatewayEntered = false
    private var revoked: Failure?
    private var nativeDrain: Task<Failure?, Never>?
    private var closing: Closing?
    private var unresolved: (context: DeviceRequestContext, peer: PairingPeerBinding?)?
    private var reconciling = false

    var canRelease: Bool {
        guard case .finished(let result) = closing else { return false }
        return result.drained && unresolved == nil
    }

    init(request: WirelessPairingListenerRequest, dependencies: WirelessPairingListenerDependencies) {
        self.request = request
        self.dependencies = dependencies
    }

    func run(decisions: any DecisionPort, pins: any PairingPINPort)
        async -> (Result<PairingRecordRef, Failure>, WirelessPairingListenerCleanup)
    {
        if let revoked { return (.failure(revoked), await finish()) }
        let worker = Task { await self.accept(decisions: decisions, pins: pins) }
        self.worker = worker
        let timer = Task { await self.watchDeadline() }

        let result = await worker.value
        timer.cancel()
        fence(.cancelled)
        return (result, await finish())
    }

    func revoke(_ code: FailureCode) {
        fence(code)
        worker?.cancel()
    }

    func stop() async -> WirelessPairingListenerCleanup {
        if case .finished(let result) = closing, !result.drained {
            closing = nil
            nativeDrain = nil
        }
        revoke(.cancelled)
        return await finish()
    }

    func reconcile() async throws -> WirelessPairingListenerReadback.Outcome {
        guard let unresolved, case .finished(let cleanup) = closing, cleanup.drained, !reconciling else {
            throw WirelessPairingFailure.make(.unavailable, request.context)
        }
        let context = unresolved.context
        if Task.isCancelled { throw WirelessPairingFailure.make(.cancelled, context) }
        reconciling = true
        defer { reconciling = false }

        let readback: WirelessPairingListenerReadback
        do {
            readback = try await dependencies.reconcile(request, context)
        } catch {
            throw WirelessPairingFailure.make(.unknownOutcome, context)
        }
        guard readback.context == context, readback.listener == request else {
            throw WirelessPairingFailure.make(.staleGeneration, context)
        }
        if case .staged(let record) = readback.outcome {
            guard let peer = unresolved.peer, record.peer == peer, record.status == .unverified,
                  (try? record.validate(expectedDevice: peer.deviceID, currentScope: context.scope,
                                        currentGenerations: context.generations)) != nil else {
                throw WirelessPairingFailure.make(.staleGeneration, context)
            }
        }
        self.unresolved = nil
        return readback.outcome
    }

    private func fence(_ code: FailureCode) {
        if revoked == nil { revoked = WirelessPairingFailure.make(code, request.context) }
        if gatewayEntered, nativeDrain == nil {
            let stop = dependencies.stopAndDrain
            let request = self.request
            nativeDrain = Task.detached {
                do {
                    try await stop(request)
                    return nil
                } catch {
                    return WirelessPairingFailure.make(.unknownOutcome, request.context, phase: .cleaning)
                }
            }
        }
    }

    private func finish() async -> WirelessPairingListenerCleanup {
        let id: UUID
        let task: Task<WirelessPairingListenerCleanup, Never>
        switch closing {
        case .finished(let cleanup):
            return cleanup
        case .pending(let current, let existing):
            id = current
            task = existing
        case nil:
            id = UUID()
            let drain = nativeDrain
            let worker = self.worker
            let exchange = self.exchange
            task = Task.detached {
                if let failure = await drain?.value { return .init(drained: false, failure: failure) }
                _ = await worker?.value
                let failure = await exchange?.close()
                return .init(drained: true, failure: failure)
            }
            closing = .pending(id, task)
        }
        let result = await task.value
        if case .pending(let current, _) = closing, current == id {
            closing = .finished(result)
            if result.drained {
                worker = nil
                exchange = nil
            }
        }
        return result
    }

    private func watchDeadline() async {
        do {
            while !Task.isCancelled {
                let now = dependencies.clock.now()
                if request.context.deadline.isExpired(at: now) {
                    revoke(.deadlineExceeded)
                    return
                }
                try await dependencies.sleep(request.context.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds)
            }
        } catch {
            if !Task.isCancelled { revoke(.unavailable) }
        }
    }

    private func verifyLifetime() throws {
        if let revoked { throw revoked }
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
                             at: dependencies.clock.now())
    }

    private func verifyListener() async throws {
        try verifyLifetime()
        let current = try await dependencies.admit(request)
        try verifyLifetime()
        let now = dependencies.clock.now()
        guard current.request == request, current.observedAt <= now else {
            throw WirelessPairingFailure.make(.staleGeneration, request.context)
        }
        guard current.expiresAt > now, case .qualified = current.status else {
            throw WirelessPairingFailure.make(.unavailable, request.context)
        }
    }

    private func verifyPeer(_ observation: WirelessPairingListenerObservation) async throws -> WirelessPairingListenerPeer {
        try await verifyListener()
        let result = try await dependencies.identifyPeer(observation)
        try verifyLifetime()
        let pairing = result.pairing
        let peer = result.admission
        let context = pairing.context
        let expected = try Scope(installationID: request.context.scope.installationID, deviceID: pairing.expectedDevice)
        let now = dependencies.clock.now()
        guard pairing.role == .passive, pairing.protocolKind == .remotePairing,
              pairing.candidate == observation.candidate, peer.candidate == observation.candidate,
              context.scope == expected, context.operation == request.context.operation,
              context.deadline.instant <= request.context.deadline.instant,
              peer.peer.deviceID == pairing.expectedDevice, peer.peer.protocolKind == pairing.protocolKind,
              peer.capability.observedAt <= now else {
            throw WirelessPairingFailure.make(.staleGeneration, request.context)
        }
        let capability = try CapabilityRequest(target: pairing.expectedDevice, capability: .pairPassive,
                                               key: request.key, context: context)
        do {
            try peer.capability.validate(for: capability, currentScope: peer.scope,
                                         currentGenerations: peer.generations, at: now)
        } catch let failure as Failure {
            // This check is still part of the pre-authorization listener transition.
            let original = request.context
            throw Failure(classification: failure.classification, operationID: original.operation.operationID,
                          attemptID: original.operation.attemptID, scope: original.scope)
        }
        guard case .qualified = peer.capability.status else {
            throw WirelessPairingFailure.make(.unavailable, context)
        }
        return result
    }

    private func accept(decisions: any DecisionPort, pins: any PairingPINPort) async -> Outcome {
        let context = request.context
        var identifiedPeer: WirelessPairingListenerPeer?
        do {
            try await verifyListener()
            try verifyLifetime()
            gatewayEntered = true
            let observation = try await dependencies.listen(request)
            try verifyLifetime()
            guard observation.listener == request, observation.receivingInterface == request.interface,
                  observation.candidate.route == request.key.route,
                  observation.candidate.protocols.contains(.remotePairing) else {
                throw WirelessPairingFailure.make(.staleGeneration, context)
            }
            let peer = try await verifyPeer(observation)
            try verifyLifetime()
            let pairing = peer.pairing
            identifiedPeer = peer
            let exchange = WirelessPairingExchange(request: pairing, expectedPeer: peer.admission.peer,
                clock: dependencies.clock, decisions: decisions, pins: pins, discardPIN: dependencies.discardPIN,
                requiresPINInput: peer.pinSource == .protectedInput) {
                    let current = try await self.verifyPeer(observation)
                    guard current.pairing == pairing, current.pinSource == peer.pinSource else {
                        throw WirelessPairingFailure.make(.staleGeneration, pairing.context)
                    }
                    return current.admission
                }
            self.exchange = exchange
            let record = try await dependencies.pair(request, pairing, exchange, exchange)
            guard await exchange.completed, record.peer == peer.admission.peer, record.status == .unverified,
                  (try? record.validate(expectedDevice: pairing.expectedDevice, currentScope: pairing.context.scope,
                                        currentGenerations: pairing.context.generations)) != nil else {
                throw WirelessPairingFailure.make(.unknownOutcome, pairing.context)
            }
            return .success(record)
        } catch let failure as Failure where failure.operationID == context.operation.operationID &&
            failure.attemptID == context.operation.attemptID && failure.effectCertainty != .confirmed &&
            (failure.scope == context.scope || identifiedPeer.map { $0.pairing.context.scope == failure.scope } == true) {
            if let revoked, failure.effectCertainty == .cancelled { return .failure(revoked) }
            return retainUncertain(failure, peer: identifiedPeer)
        } catch {
            if !gatewayEntered || (identifiedPeer == nil && error is CancellationError) {
                let code: FailureCode = error is CancellationError ? .cancelled : .unavailable
                return .failure(revoked ?? WirelessPairingFailure.make(code, context))
            }
            let failure = WirelessPairingFailure.make(.unknownOutcome, identifiedPeer?.pairing.context ?? context)
            return retainUncertain(failure, peer: identifiedPeer)
        }
    }

    private func retainUncertain(_ failure: Failure, peer: WirelessPairingListenerPeer?) -> Outcome {
        if failure.effectCertainty == .unknown || failure.effectCertainty == .partial {
            unresolved = (peer?.pairing.context ?? request.context, peer?.admission.peer)
        }
        return .failure(failure)
    }
}
