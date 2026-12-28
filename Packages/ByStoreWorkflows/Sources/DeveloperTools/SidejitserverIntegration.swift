import ByStoreDomain
import CryptoKit
import Foundation

/// M13's scoped client for a user-selected SideJITServer and one admitted developer operation.
public struct SideJITServerIntegration: Sendable {
    public struct LiveTarget: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let identity: DeviceIdentitySnapshot
        public let scope: Scope
        public let generations: ContextGenerations
        public let configurationRevision: ConfigurationRevision
        public let osMajorVersion: Int
        public let process: JITProcessIdentity
        public let services: [ServiceGenerationReference]
        public let sessionGeneration: JITSessionGeneration?

        public init(identity: DeviceIdentitySnapshot, scope: Scope, generations: ContextGenerations,
                    configurationRevision: ConfigurationRevision, osMajorVersion: Int, process: JITProcessIdentity,
                    services: [ServiceGenerationReference], sessionGeneration: JITSessionGeneration? = nil) {
            self.identity = identity
            self.scope = scope
            self.generations = generations
            self.configurationRevision = configurationRevision
            self.osMajorVersion = osMajorVersion
            self.process = process
            self.services = services
            self.sessionGeneration = sessionGeneration
        }

        public var description: String { "SideJITServer.LiveTarget(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Response: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let url: URL
        public let statusCode: Int
        public let body: Data

        public init(url: URL, statusCode: Int, body: Data) {
            self.url = url
            self.statusCode = statusCode
            self.body = body
        }

        public var description: String { "SideJITServer.Response(status: \(statusCode), bytes: \(body.count))" }
        public var debugDescription: String { description }
    }

    public struct Acknowledgement: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let evidence: RedactedEvidence
        public let snapshot: OperationSnapshot
        fileprivate let request: JITRequest
        fileprivate let peer: PairingPeerBinding
        fileprivate let observedAt: MonotonicInstant

        fileprivate init(evidence: RedactedEvidence, snapshot: OperationSnapshot, request: JITRequest,
                         peer: PairingPeerBinding, observedAt: MonotonicInstant) {
            self.evidence = evidence
            self.snapshot = snapshot
            self.request = request
            self.peer = peer
            self.observedAt = observedAt
        }

        public var description: String { "SideJITServer.Acknowledgement(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Result: Sendable {
        case acknowledged(Acknowledgement)
        case existing(OperationSnapshot)
        case reconciliationRequired(DeviceRequestContext, primary: Failure, journalFailure: Failure?)
    }

    public typealias Journal = @Sendable (JournalCommand, OperationOwner, JournalRecoveryMetadata) async throws -> JournalReceipt
    public typealias Transport = @Sendable (URL, MonotonicDeadline) async throws -> Response
    /// The original decision owner consumes consent for the exact selected origin and attempt.
    public typealias ConsumeLegacyConsent = @Sendable (JITServerConsent, DeviceRequestContext) async throws -> Void

    static let maximumResponseBytes = 4_096
    private let journal: Journal
    private let current: @Sendable (JITRequest) async throws -> LiveTarget
    private let consumeLegacyConsent: ConsumeLegacyConsent?
    private let transport: Transport
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date

    public init(
        journal: @escaping Journal, current: @escaping @Sendable (JITRequest) async throws -> LiveTarget,
        consumeLegacyConsent: ConsumeLegacyConsent? = nil, transport: Transport? = nil,
        clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.journal = journal
        self.current = current
        self.consumeLegacyConsent = consumeLegacyConsent
        self.transport = transport ?? { url, deadline in
            try await Self.send(url, deadline: deadline, clock: clock)
        }
        self.clock = clock
        self.wallTime = wallTime
    }

    public func submit(
        _ request: JITRequest, selectedPeer: PairingPeerBinding, prerequisites: DeveloperPrerequisites,
        initial: OperationSnapshot, idempotencyKey: RequestID
    ) async throws -> Result {
        let context = request.context
        guard case .server(let origin) = request.executionPath, initial.plan.kind == .jit,
              initial.operationID == context.operation.operationID, initial.attemptID == context.operation.attemptID,
              initial.plan.requestID == idempotencyKey, initial.scope == context.scope,
              initial.generations == context.generations, initial.plan.context.interactionPolicy == .foreground,
              initial.plan.deadline.instant == context.deadline.instant,
              selectedPeer.deviceID == request.deviceID, selectedPeer.protocolKind == request.protocolKind else {
            throw failure(.invalidInput, request)
        }
        if origin.isPlaintextHTTP && consumeLegacyConsent == nil { throw failure(.userRejected, request) }

        let url = try address(origin, device: selectedPeer.liveIdentifier.rawValue,
                              bundle: request.application.key.effectiveBundleID.rawValue, request: request)
        try await validateLive(request, selectedPeer: selectedPeer, prerequisites: prerequisites, initial: initial,
                                   key: idempotencyKey)
        let command = JournalCommand.admit(plan: initial.plan, initialSnapshot: initial)
        let admission = try await journal(command, .developerTools, JournalRecoveryMetadata(operationResources: .resourceFree))
        try verify(admission, for: initial)
        switch admission.outcome {
        case .duplicate(let existing):
            return .existing(existing)
        case .unknown(let primary):
            return .reconciliationRequired(context, primary: primary, journalFailure: nil)
        case .admitted(let actual) where actual == initial:
            break
        default:
            throw failure(.invariantViolation, request)
        }

        var snapshot = initial
        var dispatchMayHaveStarted = false
        let effectID = EffectID(UUID())
        do {
            if let consent = request.consent, let consumeLegacyConsent {
                try await consumeLegacyConsent(consent, context)
            }
            try await validateLive(request, selectedPeer: selectedPeer, prerequisites: prerequisites, initial: initial,
                                       key: idempotencyKey)
            let accepted = OperationPlanAdmissionEvidence(requestID: idempotencyKey, version: initial.plan.version,
                disposition: .accepted, at: clock.now())
            snapshot = try await apply(.transition(to: .queued, evidence: .planAdmitted(accepted)), to: snapshot)
            let ready = OperationReadinessEvidence(dependencies: .satisfied, conflictLock: .satisfied,
                preconditions: .satisfied, currentGenerations: context.generations, at: clock.now())
            snapshot = try await apply(.transition(to: .running, evidence: .readiness(ready)), to: snapshot)

            let routeBinding = "\(url.absoluteString)\n\(request.process.processStartObservationID.rawValue.uuidString)"
            let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Data(routeBinding.utf8))))
            let effect = OperationEffectIntent(operationID: initial.operationID, effectID: effectID,
                attemptID: context.operation.attemptID, planVersion: initial.plan.version, kind: .jitMutation,
                scope: context.scope, generations: context.generations,
                subjectIDs: [.device(request.deviceID), .installedApplication(request.application.key)],
                desiredDigest: digest, deadline: context.deadline, requiresObservation: true)
            snapshot = try await apply(.effectIntended(effect, at: clock.now()), to: snapshot)
            try await validateLive(request, selectedPeer: selectedPeer, prerequisites: prerequisites, initial: initial,
                                       key: idempotencyKey)
            snapshot = try await apply(.effectSubmitted(effectID: effectID, attemptID: initial.attemptID, at: clock.now()), to: snapshot)
            try await validateLive(request, selectedPeer: selectedPeer, prerequisites: prerequisites, initial: initial,
                                       key: idempotencyKey)

            dispatchMayHaveStarted = true
            let response = try await transport(url, context.deadline)
            let observedAt = clock.now()
            try await validateLive(request, selectedPeer: selectedPeer, prerequisites: prerequisites, initial: initial,
                                       key: idempotencyKey)
            let evidence = try acknowledgement(response, expected: url, request: request)
            let receipt = EffectReceipt(operationID: effect.operationID, effectID: effectID, scope: context.scope,
                generations: context.generations, subjectIDs: effect.subjectIDs, recordedAt: wallTime(),
                certainty: .partial, evidence: evidence)
            snapshot = try await apply(.effectAcknowledged(receipt, attemptID: initial.attemptID), to: snapshot)
            try await validateLive(request, selectedPeer: selectedPeer, prerequisites: prerequisites, initial: initial,
                                       key: idempotencyKey)
            return .acknowledged(Acknowledgement(evidence: evidence, snapshot: snapshot, request: request,
                                                 peer: selectedPeer, observedAt: observedAt))
        } catch {
            if !dispatchMayHaveStarted, !snapshot.hasUnresolvedEffects {
                if let typed = error as? Failure, typed.effectCertainty == .unknown || typed.effectCertainty == .partial {
                    return .reconciliationRequired(context, primary: typed, journalFailure: nil)
                }
                let primary = normalized(error, for: request)
                if !Task.isCancelled {
                    do {
                        try await recordRefusal(primary, in: snapshot)
                    } catch {
                        return .reconciliationRequired(context, primary: primary,
                            journalFailure: normalized(error, for: request, fallback: .persistenceFailure))
                    }
                }
                throw primary
            }
            let code = (error as? Failure)?.code ?? (error is CancellationError ? .cancelled : .transportFailure)
            let primary = failure(code, request, uncertainty: true)
            var journalFailure: Failure?
            if !Task.isCancelled {
                do {
                    if snapshot.effects.contains(where: { $0.intent.effectID == effectID && $0.status != .unknown }) {
                        snapshot = try await apply(.effectMarkedUnknown(effectID: effectID, attemptID: initial.attemptID),
                                                   to: snapshot)
                    }
                    if snapshot.hasUnresolvedEffects {
                        _ = try await apply(.transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)),
                                            to: snapshot)
                    }
                } catch {
                    journalFailure = (error as? Failure) ?? failure(.persistenceFailure, request, uncertainty: true)
                }
            }
            return .reconciliationRequired(context, primary: primary, journalFailure: journalFailure)
        }
    }

    /// The owner supplies a current observation from the device after the acknowledged request.
    /// This read-only path never contacts the server again.
    public func corroborate(
        _ acknowledgement: Acknowledgement,
        observe: @Sendable (JITRequest) async throws -> JITObservation?
    ) async throws -> JITObservation? {
        let request = acknowledgement.request
        let before = try await currentTarget(request)
        try validateIdentity(before, request: request, peer: acknowledgement.peer, snapshot: acknowledgement.snapshot)
        let observation: JITObservation
        do {
            guard let readback = try await observe(request) else { return nil }
            observation = readback
        } catch { throw normalized(error, for: request) }
        let after = try await currentTarget(request)
        try validateIdentity(after, request: request, peer: acknowledgement.peer, snapshot: acknowledgement.snapshot)
        guard case .independentlyVerified = observation.state,
              observation.observedAt >= acknowledgement.observedAt,
              let generation = after.sessionGeneration, generation == before.sessionGeneration else {
            return nil
        }
        try observation.validate(for: request, currentScope: after.scope, currentGenerations: after.generations,
            currentProcess: after.process, currentServices: after.services, currentSessionGeneration: generation, at: clock.now())
        return observation
    }

    private func validateLive(
        _ request: JITRequest, selectedPeer: PairingPeerBinding, prerequisites: DeveloperPrerequisites,
        initial: OperationSnapshot, key: RequestID
    ) async throws {
        let live = try await currentTarget(request)
        try validateIdentity(live, request: request, peer: selectedPeer, snapshot: initial)
        let now = clock.now()
        let context = request.context
        let decision = DecisionValidationContext(operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: live.generations)
        try request.validateForSubmission(idempotencyKey: key, currentScope: live.scope, currentGenerations: live.generations,
            currentProcess: live.process, currentServices: live.services, decisionContext: decision, at: now)
        try prerequisites.validate(for: request, currentScope: live.scope, currentGenerations: live.generations,
            currentProcess: live.process, currentServices: live.services, at: now)
        try prerequisites.requireReadyForSubmission(at: now)
    }

    private func currentTarget(_ request: JITRequest) async throws -> LiveTarget {
        if Task.isCancelled { throw failure(.cancelled, request) }
        do { return try await current(request) }
        catch { throw normalized(error, for: request) }
    }

    private func validateIdentity(
        _ live: LiveTarget, request: JITRequest, peer: PairingPeerBinding, snapshot: OperationSnapshot
    ) throws {
        try request.validateFrozenContext(currentScope: live.scope, currentGenerations: live.generations,
            currentProcess: live.process, currentServices: live.services, at: clock.now())
        guard live.identity.peer == peer, live.identity.operatingSystemBuild == request.capabilityRequest.key.osBuild,
              live.configurationRevision == snapshot.plan.context.configurationRevision else {
            throw failure(.staleGeneration, request)
        }
        guard live.osMajorVersion >= 17 else { throw failure(.unavailable, request) }
    }

    private func recordRefusal(_ failure: Failure, in snapshot: OperationSnapshot) async throws {
        let evidence: OperationTransitionEvidence
        switch snapshot.state {
        case .created: evidence = .invalidPlan(failure)
        case .queued: evidence = .planInvalidated(failure)
        case .running: evidence = .knownFailure(failure)
        default: throw failure
        }
        _ = try await apply(.transition(to: .failed, evidence: evidence), to: snapshot)
    }

    private func apply(_ payload: OperationEventPayload, to before: OperationSnapshot) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
            expectedRevision: before.revision, payload: payload)
        let committed = try OperationReducer().reduce(before, event)
        let command: JournalCommand
        if committed.state.isTerminal {
            command = .commitOutcome(event: try CommittedOperationEvent(before: before, event: event,
                committedSnapshot: committed), installedState: nil)
        } else {
            command = .transition(before: before, event: event, committedSnapshot: committed)
        }
        let receipt = try await journal(command, .developerTools,
            JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree))
        try verify(receipt, for: before)
        let envelope: CommittedOperationEvent
        switch receipt.outcome {
        case .unknown(let failure): throw failure
        case .outcomeCommitted(let outcome, installedState: nil) where committed.state.isTerminal: envelope = outcome
        case .transitioned(let outcome) where !committed.state.isTerminal: envelope = outcome
        default: throw invalidReceipt(before)
        }
        guard envelope.event == event, envelope.committedRevision == committed.revision else {
            throw invalidReceipt(before)
        }
        return committed
    }

    private func invalidReceipt(_ before: OperationSnapshot) -> Failure {
        Failure(classification: FailureClassification(domain: .persistence, code: .integrityFailure,
            phase: .committing, retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
            operationID: before.operationID, attemptID: before.attemptID, scope: before.scope)
    }

    private func verify(_ receipt: JournalReceipt, for snapshot: OperationSnapshot) throws {
        guard receipt.operationID == snapshot.operationID, receipt.owner == .developerTools,
              receipt.revision.scope == snapshot.scope, receipt.revision.generations == snapshot.generations else {
            throw invalidReceipt(snapshot)
        }
    }

    private func address(_ origin: JITServerOrigin, device: String, bundle: String, request: JITRequest) throws -> URL {
        let validComponent: (String) -> Bool = { value in
            !value.isEmpty && value != "." && value != ".." && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
        }
        guard validComponent(device), validComponent(bundle) else { throw failure(.invalidInput, request) }
        return origin.url.appendingPathComponent(device, isDirectory: false).appendingPathComponent(bundle, isDirectory: false)
    }

    private func acknowledgement(_ response: Response, expected: URL, request: JITRequest) throws -> RedactedEvidence {
        guard response.url == expected, (200..<300).contains(response.statusCode) else {
            throw failure(.transportFailure, request, uncertainty: true)
        }
        let marker = "Enabled JIT for "
        guard response.body.count <= Self.maximumResponseBytes,
              let text = String(data: response.body, encoding: .utf8) else {
            throw failure(.unknownOutcome, request, uncertainty: true)
        }
        let message = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        guard message.hasPrefix(marker), message.count > marker.count,
              message.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              !message.contains("<"), !message.contains(">") else {
            throw failure(.unknownOutcome, request, uncertainty: true)
        }
        return RedactedEvidence(level: .serviceAcknowledged)
    }

    private func normalized(_ error: any Error, for request: JITRequest, fallback: FailureCode = .unavailable) -> Failure {
        (error as? Failure) ?? failure(error is CancellationError ? .cancelled : fallback, request)
    }

    private func failure(_ code: FailureCode, _ request: JITRequest, uncertainty: Bool = false) -> Failure {
        let cancelled = code == .cancelled
        let classification = FailureClassification(
            domain: cancelled ? .cancellation : (code == .userRejected ? .authorization : .transport),
            code: code, phase: uncertainty ? .observing : .validating,
            retry: uncertainty ? .afterReconciliation : .never,
            effectCertainty: uncertainty ? .unknown : (cancelled ? .cancelled : .unavailable),
            recoveryAction: uncertainty ? .reconcileEffect : .none
        )
        return Failure(classification: classification, operationID: request.context.operation.operationID,
            attemptID: request.context.operation.attemptID, scope: request.context.scope)
    }

    static func send(
        _ url: URL, deadline: MonotonicDeadline, clock: any MonotonicClock, inspectErrorBody: Bool = false
    ) async throws -> Response {
        try Task.checkCancellation()
        let now = clock.now()
        guard now < deadline.instant else { throw URLError(.timedOut) }
        let timeout = Double(deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: NoServerRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let (bytes, result) = try await session.bytes(for: request)
        guard let http = result as? HTTPURLResponse, http.url == url else { throw URLError(.badServerResponse) }
        if !inspectErrorBody && !(200..<300).contains(http.statusCode) {
            return Response(url: url, statusCode: http.statusCode, body: Data())
        }
        guard http.expectedContentLength <= maximumResponseBytes else { throw URLError(.dataLengthExceedsMaximum) }
        var body = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard !deadline.isExpired(at: clock.now()) else { throw URLError(.timedOut) }
            guard body.count < maximumResponseBytes else { throw URLError(.dataLengthExceedsMaximum) }
            body.append(byte)
        }
        return Response(url: url, statusCode: http.statusCode, body: body)
    }
}

private final class NoServerRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
