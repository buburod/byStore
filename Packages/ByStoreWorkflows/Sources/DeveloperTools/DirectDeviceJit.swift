import ByStoreDomain
import Foundation

/// One M13 owner for an approved foreground operation. Only the journal and
/// its committed outbox survive restart. A capability is always observed live.
public actor DirectDeviceJit: DeveloperToolsPort {
    public struct Target: Equatable, Sendable, CustomDebugStringConvertible {
        public let request: JITRequest
        public let plan: OperationPlan
        public let sessionID: JITSessionID
        public let generation: JITSessionGeneration

        /// The owner binds the approved application revision, process start,
        /// configuration and service selection to the frozen plan version.
        public init(request: JITRequest, plan: OperationPlan, sessionID: JITSessionID,
                    generation: JITSessionGeneration) throws {
            let context = request.context
            guard request.executionPath == .direct, request.interactionPolicy == .foreground,
                  generation.rawValue > 0, context.generations.pairing != nil,
                  plan.kind == .jit, plan.context.interactionPolicy == .foreground,
                  plan.operationID == context.operation.operationID, plan.requestID == request.requestID,
                  plan.parentOperationID == context.operation.parentOperationID,
                  plan.context.scope == context.scope, plan.context.generations == context.generations,
                  plan.deadline == context.deadline else {
                throw Failure(classification: .init(domain: .authorization, code: .invalidInput, phase: .validating,
                    retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
            }
            self.request = request
            self.plan = plan
            self.sessionID = sessionID
            self.generation = generation
        }

        public var debugDescription: String { "DirectDeveloperTarget(<redacted>)" }
    }

    /// The selected M10 owner retains both leases and the original connection.
    /// Each DEV-0039 call checks its current binding at handoff and returns its
    /// independent service observation. Close drains even an uncertain call.
    public struct Service: Sendable {
        public typealias Perform = @Sendable (DeviceCommand, DeviceLease, OperationEffect) async throws -> DeviceObservation
        let entry: DeviceLease
        let detach: DeviceLease
        let perform: Perform
        let close: @Sendable () async throws -> Void

        public init(entry: DeviceLease, detach: DeviceLease, perform: @escaping Perform,
                    close: @escaping @Sendable () async throws -> Void) {
            self.entry = entry
            self.detach = detach
            self.perform = perform
            self.close = close
        }
    }

    public typealias Events = @Sendable (OperationSnapshot, EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error>
    public typealias Journal = @Sendable (JournalCommand, OperationOwner, JournalRecoveryMetadata) async throws -> JournalReceipt

    private let target: Target
    private let permissions: DeveloperModeAndPermissions
    private let current: @Sendable () async throws -> Target
    private let prepare: @Sendable (DeveloperTarget) async throws -> DdiAcquisition.Staged
    private let connect: @Sendable (DeveloperPrerequisites) async throws -> Service
    private let observe: @Sendable (Target) async throws -> JITObservation
    private let journal: Journal
    private let committedEvents: Events
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var worker: Task<Void, Never>?
    private var stopRequested = false
    public private(set) var failure: Failure?
    public private(set) var cleanupFailure: Failure?
    public private(set) var recordingFailure: Failure?

    private var request: JITRequest { target.request }
    private var context: DeviceRequestContext { request.context }
    private var id: OperationID { target.plan.operationID }
    private var attempt: AttemptID { context.operation.attemptID }

    /// The image owner keeps its staged leases. The direct operation consumes
    /// an independently verified mounted-image fact and acquires no file holds.
    public init(target: Target, permissions: DeveloperModeAndPermissions,
                current: @escaping @Sendable () async throws -> Target,
                prepare: @escaping @Sendable (DeveloperTarget) async throws -> DdiAcquisition.Staged,
                connect: @escaping @Sendable (DeveloperPrerequisites) async throws -> Service,
                observe: @escaping @Sendable (Target) async throws -> JITObservation,
                journal: @escaping Journal, events: @escaping Events,
                clock: any MonotonicClock, date: @escaping @Sendable () -> Date) {
        self.target = target
        self.permissions = permissions
        self.current = current
        self.prepare = prepare
        self.connect = connect
        self.observe = observe
        self.journal = journal
        committedEvents = events
        self.clock = clock
        self.date = date
    }

    public func prerequisites(_ candidate: JITRequest) async throws -> DeveloperPrerequisites {
        guard candidate == request else { throw issue(.staleGeneration) }
        try await requireLive()
        let facts = try await permissions.prerequisites(candidate)
        try await requireLive()
        try facts.validate(for: request, currentScope: context.scope, currentGenerations: context.generations,
                           currentProcess: request.process, currentServices: request.requiredServices, at: clock.now())
        return facts
    }

    public func prepareImage(_ device: DeveloperTarget) async throws -> DeveloperImagePlan {
        let selection = device.capabilityRequest
        let key = request.capabilityRequest.key
        guard selection.context == context, selection.target == request.deviceID,
              selection.key.protocolKind == request.protocolKind, selection.key.osBuild == key.osBuild,
              selection.key.backend == key.backend, selection.key.artifactDigest == key.artifactDigest,
              selection.key.deviceFamily == key.deviceFamily, selection.key.route == key.route else {
            throw issue(.staleGeneration)
        }
        try await requireLive()
        do {
            let plan = try await prepare(device).plan
            try await requireLive()
            guard plan.target == device else { throw issue(.staleGeneration) }
            try plan.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
            return plan
        } catch { throw normalized(error) }
    }

    public func submit(_ candidate: JITRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        guard candidate == request, idempotencyKey == target.plan.requestID else { throw issue(.conflictingIdentity) }
        if let prior = try await existing() { return .init(operationID: id, cursor: prior.revision) }
        let facts = try await prerequisites(candidate)
        try facts.requireReadyForSubmission(at: clock.now())
        let initial = try OperationSnapshot(plan: target.plan, attemptID: attempt)
        let receipt = try await persist(.admit(plan: initial.plan, initialSnapshot: initial),
                                        metadata: .init(operationResources: .resourceFree))
        switch receipt {
        case .duplicate(let prior) where prior.plan == initial.plan && prior.attemptID == attempt:
            return .init(operationID: id, cursor: prior.revision)
        case .admitted(initial) where worker == nil:
            // Observation and caller lifetime cannot interrupt a native borrow.
            worker = Task { await run(initial) }
            return .init(operationID: id, cursor: initial.revision)
        default: throw issue(.integrityFailure)
        }
    }

    public func snapshot(_ operation: OperationID) async throws -> OperationSnapshot {
        guard operation == id, let value = try await existing() else { throw issue(.invalidInput) }
        return value
    }

    public func events(_ operation: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        let value = try await snapshot(operation)
        guard after.rawValue <= value.revision.rawValue else { throw issue(.invalidInput) }
        // M17 owns replay, subscription handoff, pruning errors and detachment.
        return try await committedEvents(value, after)
    }

    public func cancel(_ operation: OperationID) async throws -> CancelDisposition {
        for _ in 0..<4 {
            let before = try await snapshot(operation)
            let payload: OperationEventPayload
            let disposition: CancelDisposition
            switch before.state {
            case .succeeded, .failed, .cancelled: return .alreadyTerminal
            case .created, .queued, .waitingPrerequisites:
                payload = .transition(to: .cancelled, evidence: .cancelledBeforeStart)
                disposition = .accepted
            case .running:
                payload = .transition(to: .cancelling, evidence: .cancellationRequested)
                disposition = .awaitingUninterruptibleCall
            case .cancelling: return .awaitingUninterruptibleCall
            case .interrupted, .recoveryRequired: throw issue(.unavailable)
            }
            stopRequested = true
            do {
                _ = try await apply(payload, before)
                return disposition
            } catch let error as Failure where error.code == .staleGeneration { continue }
        }
        throw issue(.staleGeneration)
    }

    public func reconcile(_ operation: OperationID) async throws -> RecoveryPlan {
        let before = try await snapshot(operation)
        guard [.recoveryRequired, .interrupted, .waitingPrerequisites].contains(before.state) else { throw issue(.unavailable) }
        try await requireCurrentTarget()
        let unresolved = before.effects.filter(\.isUnresolved)
        let now = clock.now().uptimeNanoseconds
        // A proposal can outlive a dispatch deadline. It confers no live permission.
        let expiry = MonotonicInstant(uptimeNanoseconds: now + min(UInt64.max - now, 60_000_000_000))
        let proposal = try RecoveryPlan(id: UUID(), snapshot: before, currentScope: context.scope,
            currentGenerations: context.generations,
            action: before.state == .recoveryRequired && !unresolved.isEmpty ? .reconcileEffects : .requireUserAction,
            effectIDs: Set(unresolved.map(\.intent.effectID)), observations: unresolved.compactMap(\.observation),
            receipts: unresolved.compactMap(\.receipt), expiresAt: .init(instant: expiry), issuedAt: clock.now())
        let receipt = try await persist(.saveRecoveryProposal(proposal), metadata: .init(operationResources: .unchanged))
        guard receipt == .recoveryStored(proposal) else { throw issue(.integrityFailure) }
        guard try await snapshot(operation) == before else { throw issue(.staleGeneration) }
        try await requireCurrentTarget()
        guard !proposal.expiresAt.isExpired(at: clock.now()) else { throw issue(.deadlineExceeded) }
        return proposal
    }

    public func session(_ session: JITSessionID) async throws -> JITObservation {
        guard session == target.sessionID else { throw issue(.invalidInput) }
        let before = try await snapshot(id)
        guard before.state == .succeeded || before.state == .recoveryRequired else { throw issue(.unavailable) }
        let result = try await readSession()
        guard try await snapshot(id) == before else { throw issue(.staleGeneration) }
        try await requireLive()
        try validate(result, since: result.observedAt)
        // A live read can contribute evidence during recovery, but cannot
        // settle a missing detach, drain or outcome receipt on its own.
        if before.state == .recoveryRequired, case .independentlyVerified = result.state {
            throw issue(.unknownOutcome, uncertain: true)
        }
        return result
    }

    /// Awaiting the owner does not cancel it or alter its journal.
    func drain() async { await worker?.value }

    private func run(_ initial: OperationSnapshot) async {
        var service: Service?
        do {
            let admission = OperationPlanAdmissionEvidence(requestID: target.plan.requestID, version: target.plan.version,
                                                          disposition: .accepted, at: clock.now())
            let queued = try await apply(.transition(to: .queued, evidence: .planAdmitted(admission)), initial)
            let facts = try await prerequisites(request)
            try facts.requireReadyForSubmission(at: clock.now())
            let ready = OperationReadinessEvidence(dependencies: .satisfied, conflictLock: .satisfied,
                preconditions: .satisfied, currentGenerations: context.generations, at: clock.now())
            let running = try await apply(.transition(to: .running, evidence: .readiness(ready)), queued)
            let opened = try await openService()
            service = opened
            guard !stopRequested else { throw issue(.cancelled) }
            let entry = try await use(opened, from: running)
            service = nil
            try await close(opened)
            try await finish(entry)
        } catch {
            let primary = normalized(error)
            if let service { do { try await close(service) } catch { cleanupFailure = normalized(error) } }
            await record(primary)
        }
    }

    private func openService() async throws -> Service {
        // Only a safe, effect-free connection failure can use the next try.
        for index in 1...3 {
            let facts = try await prerequisites(request)
            try facts.requireReadyForSubmission(at: clock.now())
            guard !stopRequested else { throw issue(.cancelled) }
            do { return try await connect(facts) }
            catch let error as Failure where index < 3 && error.retry == .safeRead &&
                error.effectCertainty == .unavailable && error.code == .transportFailure { continue }
        }
        throw issue(.unavailable)
    }

    private func close(_ service: Service) async throws {
        do { try await service.close() }
        catch {
            let problem = normalized(error, fallback: .backendFailure, phase: .cleaning)
            cleanupFailure = problem
            throw problem
        }
    }

    private func use(_ service: Service, from running: OperationSnapshot) async throws -> EffectReceipt {
        let application = request.application.key
        let generation = request.process.deviceGeneration
        let entry: DeviceCommand = request.protocolKind == .lockdown
            ? .launchDebug(application: application, processGeneration: generation)
            : .attachDebug(application: application, processID: request.process.processID, processGeneration: generation)
        let detach = DeviceCommand.detachDebug(application: application, processID: request.process.processID,
                                              processGeneration: generation)
        func intent(_ command: DeviceCommand, _ lease: DeviceLease) throws -> EffectIntent {
            guard lease.serviceGeneration.serviceID == request.capabilityRequest.key.service,
                  request.requiredServices.contains(lease.serviceGeneration) else { throw issue(.staleGeneration) }
            let value = EffectIntent(operationID: id, effectID: .init(UUID()), attemptID: attempt,
                planVersion: target.plan.version, kind: .other, scope: context.scope, generations: context.generations,
                subjectIDs: command.subjectIDs, desiredDigest: command.desiredDigest,
                deadline: .init(instant: min(lease.expiresAt, context.deadline.instant)), requiresObservation: true)
            try command.validate(lease: lease, effect: value, currentScope: context.scope,
                                 currentGenerations: context.generations, at: clock.now())
            return value
        }

        let first = try intent(entry, service.entry)
        let last = try intent(detach, service.detach)
        guard service.entry.operation == context.operation, service.detach.operation == context.operation,
              service.entry.serviceGeneration == service.detach.serviceGeneration else { throw issue(.staleGeneration) }
        let started = try await apply(.effectIntended(first, at: clock.now()), running)
        // Reserve cleanup before the first call. The reducer permits this exact
        // previously intended cleanup to drain if cancellation arrives in flight.
        _ = try await apply(.effectIntended(last, at: clock.now()), started)
        let attached = try await call(entry, service.entry, first, service, cleanup: false)
        let detached = try await call(detach, service.detach, last, service, cleanup: true)
        _ = try await recordObservation(detached, evidence: detached.evidence)
        return attached
    }

    private func call(_ command: DeviceCommand, _ lease: DeviceLease, _ intent: EffectIntent,
                      _ service: Service, cleanup: Bool) async throws -> EffectReceipt {
        // Check before recording submission, then again across the store await.
        func checkHandoff() async throws {
            try await requireLive()
            if !cleanup && stopRequested { throw issue(.cancelled) }
            try command.validate(lease: lease, effect: intent, currentScope: context.scope,
                                 currentGenerations: context.generations, at: clock.now())
        }
        let current = try await snapshot(id)
        if !cleanup && current.cancellationRequested { throw issue(.cancelled) }
        func submit(_ snapshot: OperationSnapshot) async throws -> OperationSnapshot {
            try await checkHandoff()
            return try await apply(.effectSubmitted(effectID: intent.effectID, attemptID: attempt, at: clock.now()), snapshot)
        }
        let submitted = try await cleanup ? draining(current, submit) : submit(current)
        guard let effect = submitted.effects.first(where: { $0.intent == intent }), effect.status == .submitted else {
            throw issue(.integrityFailure)
        }
        try await checkHandoff()
        let result = try await service.perform(command, lease, effect)
        try result.validate(for: intent, currentScope: context.scope, currentGenerations: context.generations)
        guard case .effect(let receipt) = result.result,
              receipt.serviceGeneration == lease.serviceGeneration else { throw issue(.integrityFailure) }
        guard result.evidence == .readBackVerified, receipt.evidence.level == .independentlyObserved,
              receipt.certainty == .confirmed else {
            throw issue(receipt.certainty == .partial ? .partialEffect : .unknownOutcome, uncertain: true)
        }
        _ = try await draining(snapshot(id)) { before in
            try await apply(.effectAcknowledged(receipt, attemptID: attempt), before)
        }
        return receipt
    }

    private func finish(_ entry: EffectReceipt) async throws {
        let value = try await readSession()
        guard case .independentlyVerified(let evidence) = value.state else { throw issue(.unknownOutcome, uncertain: true) }
        let observed = try await recordObservation(entry, evidence: evidence)
        _ = try await draining(observed) { before in
            try await requireLive()
            try validate(value, since: value.observedAt)
            let proof = OperationCommitReceipt(operationID: id, attemptID: attempt, planVersion: target.plan.version,
                observedEffectIDs: Set(before.effects.filter { $0.status == .observed }.map { $0.intent.effectID }),
                outcomeDigest: target.plan.version.digest, committedAt: date())
            return try await apply(.transition(to: .succeeded, evidence: .committed(proof, at: clock.now())), before)
        }
    }

    private func recordObservation(_ receipt: EffectReceipt, evidence: RedactedEvidence) async throws -> OperationSnapshot {
        let value = Observation(id: .init(UUID()), operationID: id, effectID: receipt.effectID, scope: context.scope,
            generations: context.generations, serviceGeneration: receipt.serviceGeneration, subjectIDs: receipt.subjectIDs,
            observedAt: date(), evidence: evidence)
        return try await draining(snapshot(id)) { before in
            try await apply(.effectObserved(value, attemptID: attempt), before)
        }
    }

    private func readSession() async throws -> JITObservation {
        try await requireLive()
        let started = clock.now()
        do {
            let value = try await observe(target)
            try await requireLive()
            try validate(value, since: started)
            return value
        } catch { throw normalized(error) }
    }

    private func validate(_ value: JITObservation, since start: MonotonicInstant) throws {
        let now = clock.now()
        guard value.sessionID == target.sessionID, start <= value.observedAt, value.observedAt <= now else {
            throw issue(.staleGeneration)
        }
        try value.validate(for: request, currentScope: context.scope, currentGenerations: context.generations,
            currentProcess: request.process, currentServices: request.requiredServices,
            currentSessionGeneration: target.generation, at: now)
    }

    private func requireCurrentTarget() async throws {
        do {
            guard try await current() == target else { throw issue(.staleGeneration) }
            if Task.isCancelled { throw issue(.cancelled) }
        } catch { throw normalized(error) }
    }

    private func requireLive() async throws {
        try await requireCurrentTarget()
        try request.validateForSubmission(idempotencyKey: target.plan.requestID, currentScope: context.scope,
            currentGenerations: context.generations, currentProcess: request.process,
            currentServices: request.requiredServices, at: clock.now())
    }

    private func record(_ primary: Failure) async {
        failure = primary
        do {
            let before = try await snapshot(id)
            guard !before.state.isTerminal else { return }
            let evidence: OperationTransitionEvidence
            let state: OperationState
            if before.hasUnresolvedEffects || before.effectCertainty == .confirmed {
                failure = issue(primary.code, uncertain: true, phase: primary.phase)
                state = .recoveryRequired
                let reason: OperationRecoveryReason = before.effectCertainty == .partial ? .partialEffect :
                    before.hasUnresolvedEffects ? .effectOutcomeUnknown : .commitOutcomeUnknown
                evidence = .uncertainOutcome(reason)
            } else if before.state == .cancelling {
                state = .cancelled
                evidence = .callsDrained
            } else {
                state = .failed
                switch before.state {
                case .created: evidence = .invalidPlan(primary)
                case .queued: evidence = .planInvalidated(primary)
                case .running: evidence = .knownFailure(primary)
                default: return
                }
            }
            _ = try await draining(before) { current in
                if current.state == .cancelling && state == .failed {
                    return try await apply(.transition(to: .cancelled, evidence: .callsDrained), current)
                }
                return try await apply(.transition(to: state, evidence: evidence), current)
            }
        } catch { recordingFailure = normalized(error, fallback: .persistenceFailure, phase: .committing) }
    }

    private func existing() async throws -> OperationSnapshot? {
        do {
            let result = try await persist(.read(id, scope: context.scope, generations: context.generations, after: .init(rawValue: 0)),
                                           metadata: .init(operationResources: .unchanged))
            guard case .snapshot(let value) = result, value.plan == target.plan, value.attemptID == attempt else {
                throw issue(.staleGeneration)
            }
            return value
        } catch let error as Failure where error.code == .invalidInput { return nil }
    }

    /// Cancellation can win a journal CAS while the actor awaits persistence.
    /// Retry the receipt or cleanup write once, only over that exact reducer
    /// transition. No device call or initial submission is retried.
    private func draining(_ before: OperationSnapshot,
                          _ write: (OperationSnapshot) async throws -> OperationSnapshot) async throws -> OperationSnapshot {
        do { return try await write(before) }
        catch let failure as Failure where failure.code == .staleGeneration && before.state == .running {
            let cancellation = OperationEvent(operationID: id, attemptID: attempt, expectedRevision: before.revision,
                payload: .transition(to: .cancelling, evidence: .cancellationRequested))
            let cancelled = try OperationReducer().reduce(before, cancellation)
            guard try await snapshot(id) == cancelled else { throw failure }
            return try await write(cancelled)
        }
    }

    private func apply(_ payload: OperationEventPayload, _ before: OperationSnapshot) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: id, attemptID: attempt, expectedRevision: before.revision, payload: payload)
        let next = try OperationReducer().reduce(before, event)
        let envelope = try CommittedOperationEvent(before: before, event: event, committedSnapshot: next)
        let command: JournalCommand = next.state.isTerminal ? .commitOutcome(event: envelope, installedState: nil) :
            .transition(before: before, event: event, committedSnapshot: next)
        let result = try await persist(command, metadata: .init(operationResources: .unchanged, eventResources: .resourceFree))
        guard result == (next.state.isTerminal ? .outcomeCommitted(envelope, installedState: nil) : .transitioned(envelope)) else {
            throw issue(.integrityFailure)
        }
        return next
    }

    private func persist(_ command: JournalCommand, metadata: JournalRecoveryMetadata) async throws -> JournalReceipt.Outcome {
        do {
            let receipt = try await journal(command, .developerTools, metadata)
            guard receipt.operationID == id, receipt.owner == .developerTools,
                  receipt.revision.scope == context.scope, receipt.revision.generations == context.generations else {
                throw issue(.integrityFailure)
            }
            if case .unknown(let failure) = receipt.outcome { throw failure }
            return receipt.outcome
        } catch { throw normalized(error, fallback: .persistenceFailure, phase: .committing) }
    }

    private func normalized(_ error: Error, fallback: FailureCode = .unavailable, phase: FailurePhase = .observing) -> Failure {
        guard let error = error as? Failure else {
            return issue(error is CancellationError ? .cancelled : fallback, phase: phase)
        }
        return issue(error.code, uncertain: error.effectCertainty == .unknown || error.effectCertainty == .partial,
                     phase: error.phase)
    }

    private func issue(_ code: FailureCode, uncertain: Bool = false, phase: FailurePhase = .validating) -> Failure {
        let domain: FailureDomain = code == .cancelled || code == .deadlineExceeded ? .cancellation :
            code == .persistenceFailure ? .persistence : .device
        return Failure(classification: .init(domain: domain, code: code, phase: phase,
            retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? (code == .partialEffect ? .partial : .unknown) : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none), operationID: id, attemptID: attempt, scope: context.scope)
    }
}
