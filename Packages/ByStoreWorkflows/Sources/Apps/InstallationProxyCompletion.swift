@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M11 runs one admitted attempt under its installed-slot lock. M10 owns the
/// selected service. Only M17 may commit the slot, terminal event and outbox.
public actor InstallationProxyCompletion {
    /// M10's installed-slot query cannot attest the signed artifact or signer.
    /// The owner supplies the independent effect proof and the P08 projection.
    public struct Readback: Sendable, CustomDebugStringConvertible {
        public let observation: Observation
        public let installed: AppInstalledStateSnapshot
        public let outcomeDigest: SHA256Digest

        public init(observation: Observation, installed: AppInstalledStateSnapshot, outcomeDigest: SHA256Digest) {
            self.observation = observation
            self.installed = installed
            self.outcomeDigest = outcomeDigest
        }

        public var debugDescription: String { "InstallationReadback(<redacted>)" }
    }

    /// Keep the exact attempted publication for read-only outcome reconciliation
    /// if M17 accepted a transaction but its receipt did not reach the caller.
    public struct Recovery: Sendable, CustomDebugStringConvertible {
        public let journal: OperationSnapshot
        public let result: DeviceObservation?
        public let readback: Readback?
        public let publication: CommittedOperationEvent?
        public let primary: Failure
        public let cleanup: Failure?
        public let recordingFailure: Failure?

        public var debugDescription: String { "InstallationRecovery(<redacted>)" }
    }

    public enum Outcome: Sendable, CustomDebugStringConvertible {
        case committed(CommittedOperationEvent, AppInstalledStateSnapshot)
        case recoveryRequired(Recovery)

        public var debugDescription: String { "InstallationOutcome(<redacted>)" }
    }

    /// Check the current M11 plan, approvals, slot revision, journal and M10 lease.
    public typealias RequireCurrent = @Sendable (OperationSnapshot, DeviceCommand, DeviceLease) async throws -> Void
    public typealias Perform = @Sendable (DeviceCommand, DeviceLease, EffectIntent) async throws -> DeviceObservation
    public typealias Observe = @Sendable (OperationSnapshot, EffectReceipt) async throws -> Readback
    public typealias Persist = @Sendable (JournalCommand) async throws -> JournalReceipt
    public typealias Publish = @Sendable (CommittedOperationEvent, AppInstalledStateSnapshot) async throws -> JournalReceipt

    private let current: RequireCurrent
    private let perform: Perform
    private let observe: Observe
    private let persist: Persist
    private let publish: Publish
    private let drain: @Sendable (DeviceLease) async throws -> Void
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var consumed = false

    public init(current: @escaping RequireCurrent, perform: @escaping Perform, observe: @escaping Observe,
                persist: @escaping Persist, publish: @escaping Publish,
                drain: @escaping @Sendable (DeviceLease) async throws -> Void,
                clock: any MonotonicClock, date: @escaping @Sendable () -> Date) {
        self.current = current
        self.perform = perform
        self.observe = observe
        self.persist = persist
        self.publish = publish
        self.drain = drain
        self.clock = clock
        self.date = date
    }

    public func complete(command: DeviceCommand, lease: DeviceLease, effect: EffectIntent,
                         journal initial: OperationSnapshot) async throws -> Outcome {
        guard !consumed, initial.state == .running, initial.executionMode == .normal, !initial.cancellationRequested,
              !initial.hasUnresolvedEffects, initial.effects.contains(where: { $0.intent == effect && $0.status == .intended }),
              lease.operation == OperationIdentity(operationID: initial.operationID, attemptID: initial.attemptID,
                  parentOperationID: initial.plan.parentOperationID, requestID: initial.plan.requestID),
              case .installed(let slot) = initial.scope.appID else { throw failure(.staleGeneration, initial) }
        switch command {
        case let .installIPA(app, artifact, _, _, _, version), let .installBundle(app, artifact, _, _, _, version):
            guard app == slot, version.build != nil,
                  [.install, .reinstall, .update, .selfUpdate, .fullResign].contains(initial.plan.kind),
                  initial.effects.contains(where: {
                      $0.intent.attemptID == initial.attemptID && $0.intent.kind == .artifactWrite &&
                      $0.intent.subjectIDs == [.device(slot.deviceID), .artifact(artifact)] &&
                      $0.status == .observed && $0.certainty == .confirmed &&
                      $0.observation?.evidence.actualDigest == artifact.digest.digest
                  }) else { throw failure(.invalidInput, initial) }
        case .removeApplication(slot, _) where initial.plan.kind == .remove: break
        default: throw failure(.invalidInput, initial)
        }
        func validateLease(_ snapshot: OperationSnapshot) throws {
            if Task.isCancelled { throw failure(.cancelled, snapshot) }
            let now = clock.now()
            guard !effect.deadline.isExpired(at: now) else { throw failure(.deadlineExceeded, snapshot) }
            try command.validate(lease: lease, effect: effect, currentScope: snapshot.scope,
                                 currentGenerations: snapshot.generations, at: now)
        }
        func check(_ snapshot: OperationSnapshot) async throws {
            try validateLease(snapshot)
            try await current(snapshot, command, lease)
            try validateLease(snapshot)
        }
        do {
            try validateLease(initial)
            // Reserve this actor before the first suspension, only for a valid command and lease.
            consumed = true
            try await current(initial, command, lease)
            try validateLease(initial)
        } catch { throw failure(code(error, default: .unavailable), initial) }

        let attempt = initial.attemptID
        var latest = initial
        var result: DeviceObservation?
        var readback: Readback?
        var publication: CommittedOperationEvent?
        // The validated lease is owned by this attempt even if recording the
        // submission fails before any device call. Release it on that path too.
        var needsDrain = true
        var phase = FailurePhase.committing
        do {
            latest = try await transition(initial, .effectSubmitted(effectID: effect.effectID, attemptID: attempt, at: clock.now()))
            phase = .submitted
            try await check(latest)
            needsDrain = true
            let submittedAt = date()
            let response = try await perform(command, lease, effect)
            try response.validate(for: effect, currentScope: latest.scope, currentGenerations: latest.generations)
            guard case .effect(let receipt) = response.result, receipt.serviceGeneration == lease.serviceGeneration,
                  receipt.recordedAt >= submittedAt, receipt.recordedAt <= date(),
                  receipt.evidence.expectedDigest == effect.desiredDigest else { throw failure(.integrityFailure, latest) }
            result = response
            guard response.evidence == .readBackVerified || response.evidence == .serviceCompleted,
                  receipt.certainty == .confirmed || receipt.certainty == .partial else {
                throw failure(.unknownOutcome, latest)
            }
            phase = .committing
            latest = try await transition(latest, .effectAcknowledged(receipt, attemptID: attempt))
            phase = .observing
            guard response.evidence == .readBackVerified, receipt.evidence.level == .independentlyObserved,
                  receipt.certainty == .confirmed else { throw failure(.partialEffect, latest) }
            try await check(latest)
            let sample = try await observe(latest, receipt)
            try await check(latest)
            try validate(sample, command: command, receipt: receipt, snapshot: latest)
            readback = sample
            phase = .cleaning
            needsDrain = false
            try await drain(lease)
            try await check(latest)
            phase = .committing
            latest = try await transition(latest, .effectObserved(sample.observation, attemptID: attempt))
            try await check(latest)
            let proof = OperationCommitReceipt(operationID: latest.operationID, attemptID: attempt,
                planVersion: latest.plan.version, observedEffectIDs: Set(latest.effects.filter { $0.status == .observed }
                    .map { $0.intent.effectID }), outcomeDigest: sample.outcomeDigest, committedAt: date())
            let event = event(latest, .transition(to: .succeeded, evidence: .committed(proof, at: clock.now())))
            let terminal = try CommittedOperationEvent(before: latest, event: event,
                committedSnapshot: OperationReducer().reduce(latest, event))
            publication = terminal
            let saved = try await publish(terminal, sample.installed)
            if case .unknown(let issue) = saved.outcome { throw issue }
            guard saved.owner == .appManagement, saved.operationID == latest.operationID,
                  saved.outcome == .outcomeCommitted(terminal, installedState: sample.installed) else {
                throw failure(.integrityFailure, latest)
            }
            return .committed(terminal, sample.installed)
        } catch {
            let primary = failure(code(error, default: phase == .committing ? .persistenceFailure : .backendFailure),
                                  latest, phase: phase)
            var cleanup: Failure?
            if needsDrain {
                do { try await drain(lease) }
                catch { cleanup = failure(code(error, default: .backendFailure), latest, phase: .cleaning) }
            }
            var recording: Failure?
            if latest != initial {
                let reason: OperationRecoveryReason = latest.effects.contains { $0.certainty == .partial }
                    ? .partialEffect : latest.hasUnresolvedEffects ? .effectOutcomeUnknown : .commitOutcomeUnknown
                do { latest = try await transition(latest, .transition(to: .recoveryRequired, evidence: .uncertainOutcome(reason))) }
                catch { recording = failure(code(error, default: .persistenceFailure), latest, phase: .committing) }
            }
            return .recoveryRequired(.init(journal: latest, result: result, readback: readback, publication: publication,
                                           primary: primary, cleanup: cleanup, recordingFailure: recording))
        }
    }

    private func validate(_ sample: Readback, command: DeviceCommand, receipt: EffectReceipt,
                          snapshot: OperationSnapshot) throws {
        let state = sample.installed
        let observation = sample.observation
        guard observation.operationID == snapshot.operationID, observation.effectID == receipt.effectID,
              observation.serviceGeneration == receipt.serviceGeneration, observation.subjectIDs == command.subjectIDs,
              observation.scope == snapshot.scope, observation.generations == snapshot.generations,
              observation.observedAt >= receipt.recordedAt, state.observedAt >= observation.observedAt,
              state.observedAt <= date(),
              observation.evidence.level == .independentlyObserved || observation.evidence.level == .cryptographicallyVerified,
              observation.evidence.expectedDigest == command.desiredDigest,
              observation.evidence.actualDigest == command.desiredDigest,
              state.evidence.level == .independentlyObserved || state.evidence.level == .cryptographicallyVerified,
              state.operationID == snapshot.operationID, state.scope == snapshot.scope, state.generations == snapshot.generations,
              snapshot.scope.appID == .installed(state.key) else { throw failure(.integrityFailure, snapshot) }
        let prior: DeviceExpectedPriorState
        switch command {
        case let .installIPA(_, _, expected, _, _, target), let .installBundle(_, _, expected, _, _, target):
            guard let record = state.currentRecord, record.scope == snapshot.scope, record.version == target.version,
                  record.build == target.build else { throw failure(.integrityFailure, snapshot) }
            prior = expected
        case let .removeApplication(_, expected):
            guard state.presence == .absent else { throw failure(.integrityFailure, snapshot) }
            prior = expected
        default: throw failure(.invalidInput, snapshot)
        }
        switch prior {
        case .absent where state.lastKnownGoodRecord == nil: break
        case .present(let revision, _) where state.lastKnownGoodRecord?.revision.rawValue == revision: break
        default: throw failure(.staleGeneration, snapshot)
        }
    }

    private func transition(_ before: OperationSnapshot, _ payload: OperationEventPayload) async throws -> OperationSnapshot {
        let event = event(before, payload)
        let next = try OperationReducer().reduce(before, event)
        let expected = try CommittedOperationEvent(before: before, event: event, committedSnapshot: next)
        let receipt = try await persist(.transition(before: before, event: event, committedSnapshot: next))
        if case .unknown(let issue) = receipt.outcome { throw issue }
        guard receipt.operationID == before.operationID, receipt.owner == .appManagement,
              receipt.outcome == .transitioned(expected) else { throw failure(.integrityFailure, before) }
        return next
    }

    private func event(_ before: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
        OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                       expectedRevision: before.revision, payload: payload)
    }

    private func code(_ error: Error, default fallback: FailureCode) -> FailureCode {
        (error as? Failure)?.code ?? (error is CancellationError ? .cancelled : fallback)
    }

    private func failure(_ code: FailureCode, _ snapshot: OperationSnapshot, phase: FailurePhase = .validating) -> Failure {
        let pending = phase != .validating
        return Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: phase, retry: pending ? .afterReconciliation : .never,
            effectCertainty: pending ? .unknown : .unavailable, recoveryAction: pending ? .reconcileEffect : .none),
            operationID: snapshot.operationID, attemptID: snapshot.attemptID, scope: snapshot.scope)
    }
}
