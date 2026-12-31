import ByStoreDomain
import CryptoKit
import Foundation

/// A scope's M08 artifact port can use this coordinator for its journaled operation methods
/// while retaining its existing acquisition, staging and signing adapters.
public protocol SigningExportComposedArtifacts: ArtifactsPort {
    var signingExports: SigningExportCoordinator { get }
}

public extension SigningExportComposedArtifacts {
    func submitExport(_ request: SigningExportRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        try await signingExports.submitExport(request, idempotencyKey: idempotencyKey)
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        try await signingExports.snapshot(id)
    }

    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        try await signingExports.events(id, after: after)
    }

    func cancel(_ id: OperationID) async throws -> CancelDisposition {
        try await signingExports.cancel(id)
    }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        try await signingExports.reconcile(id)
    }
}

/// Standalone signing owns its operation and the file handoff. The signing key remains lent
/// by M06 and all operation state, file bindings and observer cursors remain in M17.
public actor SigningExportCoordinator: OperationObservationPort {
    public struct Original: Sendable {
        public let lease: ArtifactLease
        public let resource: RecoveryResource
        public let manifest: BundleManifest

        public init(lease: ArtifactLease, resource: RecoveryResource, manifest: BundleManifest) {
            self.lease = lease
            self.resource = resource
            self.manifest = manifest
        }
    }

    public struct Package: Sendable {
        public let lease: ArtifactLease
        public let resource: RecoveryResource
        public let report: VerificationReport
        public let signedInput: ArtifactID
        public let format: PackageFormat

        public init(lease: ArtifactLease, resource: RecoveryResource, report: VerificationReport,
                    signedInput: ArtifactID, format: PackageFormat) {
            self.lease = lease
            self.resource = resource
            self.report = report
            self.signedInput = signedInput
            self.format = format
        }
    }

    public struct Stage: Sendable {
        public let lease: StageLease
        public let resource: RecoveryResource
        public let retire: @Sendable (OperationSnapshot, [RecoveryResource]) async throws -> Void

        /// The stage owner writes ahead the exact resource binding before opening a writable
        /// stage. It retires that same incarnation after all borrowers have returned.
        public init(lease: StageLease, resource: RecoveryResource,
                    retire: @escaping @Sendable (OperationSnapshot, [RecoveryResource]) async throws -> Void) {
            self.lease = lease
            self.resource = resource
            self.retire = retire
        }
    }

    public struct Pipeline: Sendable {
        let openOriginal: @Sendable (SigningExportRequest) async throws -> Original
        let stage: @Sendable (Original, OperationSnapshot) async throws -> Stage
        let customize: @Sendable (CustomizationPlan, StageLease) async throws -> PreparedBundle
        let sign: @Sendable (SigningPlan, StageLease, VerificationPolicy) async throws -> SigningArtifact
        let verify: @Sendable (ArtifactRef, VerificationPolicy) async throws -> VerificationReport
        let package: @Sendable (SigningArtifact, ArtifactExportPolicy, VerificationPolicy) async throws -> Package
        let handoff: @Sendable (Package, ArtifactExportPolicy, EffectID) async throws -> EffectReceipt
        let release: @Sendable (ArtifactLease) async -> Void

        /// Sign holds M06's loan through return. Package returns the independently reopened
        /// output after checked close and M17 promotion. Handoff observes the exact user
        /// destination and records the passed effect ID in the owner's external receipt.
        public init(openOriginal: @escaping @Sendable (SigningExportRequest) async throws -> Original,
                    stage: @escaping @Sendable (Original, OperationSnapshot) async throws -> Stage,
                    customize: @escaping @Sendable (CustomizationPlan, StageLease) async throws -> PreparedBundle,
                    sign: @escaping @Sendable (SigningPlan, StageLease, VerificationPolicy) async throws -> SigningArtifact,
                    verify: @escaping @Sendable (ArtifactRef, VerificationPolicy) async throws -> VerificationReport,
                    package: @escaping @Sendable (SigningArtifact, ArtifactExportPolicy, VerificationPolicy) async throws -> Package,
                    handoff: @escaping @Sendable (Package, ArtifactExportPolicy, EffectID) async throws -> EffectReceipt,
                    release: @escaping @Sendable (ArtifactLease) async -> Void) {
            self.openOriginal = openOriginal
            self.stage = stage
            self.customize = customize
            self.sign = sign
            self.verify = verify
            self.package = package
            self.handoff = handoff
            self.release = release
        }
    }

    /// M08's owner-approved recovery adapter must validate approval and independently retire
    /// the exact prior writable resource while holding M17 recovery authority. It does not
    /// reuse any stage, caller-selected path or authority from the previous process.
    public typealias RecoverStage = @Sendable (RecoveryPlan, RecoveryAuthorization, RecoveryResource) async throws -> Void

    public typealias CommittedEvents =
        @Sendable (OperationSnapshot, EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error>

    private let scope: Scope
    private let generations: ContextGenerations
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let verification: VerificationPolicy
    private let current: LocalSigningAndNestedCode.CurrentContext
    private let pipeline: Pipeline
    private let journal: PerJobStagingAndCleanup.Journal
    private let committedEvents: CommittedEvents
    private let recoverStage: RecoverStage?
    private let reducer = OperationReducer()
    private var running: Set<OperationID> = []
    private var cancellationRequests: Set<OperationID> = []

    public init(scope: Scope, generations: ContextGenerations, clock: any MonotonicClock,
                wallTime: @escaping @Sendable () -> Date = { Date() },
                verification: VerificationPolicy, current: @escaping LocalSigningAndNestedCode.CurrentContext,
                pipeline: Pipeline, journal: @escaping PerJobStagingAndCleanup.Journal,
                events: @escaping CommittedEvents, recoverStage: RecoverStage? = nil) {
        self.scope = scope
        self.generations = generations
        self.clock = clock
        self.wallTime = wallTime
        self.verification = verification
        self.current = current
        self.pipeline = pipeline
        self.journal = journal
        committedEvents = events
        self.recoverStage = recoverStage
    }

    public func submitExport(_ request: SigningExportRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        let plan = try operationPlan(request, key: idempotencyKey)
        let identity = request.signingPlan.operation
        if let prior = try await find(plan.operationID) {
            return try duplicate(prior, plan: plan)
        }
        try await checkContext(plan, operation: request.signingPlan.operation)
        let original = try await pipeline.openOriginal(request)
        do {
            try validateOriginal(original, request: request)
            try await checkContext(plan, operation: request.signingPlan.operation)
            let initial = try OperationSnapshot(plan: plan, attemptID: identity.attemptID)
            let metadata = try JournalRecoveryMetadata(operationResources: .replace([original.resource]))
            let receipt = try await journal(.admit(plan: plan, initialSnapshot: initial), .artifacts, metadata)
            switch receipt.outcome {
            case .admitted(let snapshot):
                guard snapshot == initial, receipt.owner == .artifacts else { throw failure(.integrityFailure, plan.operationID) }
                start(request, original: original, snapshot: snapshot)
                return handle(snapshot)
            case .duplicate(let snapshot):
                let result = try duplicate(snapshot, plan: plan)
                await pipeline.release(original.lease)
                return result
            case .unknown(let failure):
                throw failure
            default:
                throw failure(.integrityFailure, plan.operationID)
            }
        } catch {
            await pipeline.release(original.lease)
            // An exact concurrent admission can already have replaced its initial resource
            // roster. Read the committed plan rather than overwriting that newer roster.
            if let failure = error as? Failure, failure.code == .staleGeneration,
               let prior = try await find(plan.operationID) {
                return try duplicate(prior, plan: plan)
            }
            throw error
        }
    }

    public func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        guard let found = try await find(id) else { throw failure(.unavailable, id) }
        return found
    }

    public func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        try await committedEvents(snapshot(id), after)
    }

    public func cancel(_ id: OperationID) async throws -> CancelDisposition {
        for _ in 0..<4 {
            let before = try await snapshot(id)
            let payload: OperationEventPayload
            let disposition: CancelDisposition
            switch before.state {
            case .cancelled, .failed, .succeeded:
                return .alreadyTerminal
            case .created, .queued, .waitingPrerequisites:
                payload = .transition(to: .cancelled, evidence: .cancelledBeforeStart)
                disposition = .accepted
            case .running:
                payload = .transition(to: .cancelling, evidence: .cancellationRequested)
                if running.contains(id) {
                    // Stop local dispatch while the journal resolves this cancellation request.
                    cancellationRequests.insert(id)
                    disposition = .awaitingUninterruptibleCall
                } else {
                    disposition = .accepted
                }
            case .cancelling:
                if running.contains(id) {
                    cancellationRequests.insert(id)
                    return .awaitingUninterruptibleCall
                }
                return .accepted
            case .interrupted, .recoveryRequired:
                throw failure(.unavailable, id)
            }
            do {
                _ = try await commit(payload, from: before)
                return disposition
            } catch let error as Failure where error.code == .staleGeneration {
                continue
            }
        }
        throw failure(.staleGeneration, id)
    }

    public func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        let before = try await snapshot(id)
        let unresolved = before.effects.filter(\.isUnresolved)
        let action: RecoveryPlanAction
        switch before.state {
        case .recoveryRequired where !unresolved.isEmpty:
            action = .reconcileEffects
        case .interrupted where !before.cancellationRequested && unresolved.isEmpty && recoverStage != nil:
            return try await proposal(for: before, action: .resumeLocalCheckpoint, checkpoint: before.plan.version.digest)
        case .recoveryRequired, .interrupted, .waitingPrerequisites:
            action = .requireUserAction
        default:
            throw failure(.unavailable, id)
        }
        return try await proposal(for: before, action: action)
    }

    /// A resume is dispatched only after an exact current proposal, separate owner approval
    /// and independent retirement of the old stage. The queued journal CAS consumes that
    /// revision-bound permit before an immutable original can be staged again.
    public func recoverInterruptedExport(_ request: SigningExportRequest, proposal recovery: RecoveryPlan,
                                         authorization: RecoveryAuthorization) async throws -> OperationHandle {
        let operation = request.signingPlan.operation
        let id = operation.operationID
        guard let requestID = operation.requestID, let recoverStage,
              recovery.action == .resumeLocalCheckpoint, !running.contains(id) else { throw failure(.unavailable, id) }
        let plan = try operationPlan(request, key: requestID)
        let before = try await snapshot(id)
        guard before.plan == plan, before.attemptID == operation.attemptID,
              before.state == .interrupted, !before.cancellationRequested,
              before.effects.allSatisfy({ $0.status == .intended }),
              recovery.checkpointDigest == plan.version.digest else { throw failure(.userRejected, id) }
        try authorization.validate(plan: recovery, snapshot: before, currentScope: scope, currentGenerations: generations,
                                   at: clock.now())
        try await checkContext(plan, operation: operation)
        let original = try await pipeline.openOriginal(request)
        do {
            try validateOriginal(original, request: request)
            let current = try await snapshot(id)
            guard !running.contains(id), current == before else { throw failure(.staleGeneration, id) }
            running.insert(id)
            do {
                try await recoverStage(recovery, authorization, original.resource)
                try await checkContext(plan, operation: operation)
                let confirmed = try await snapshot(id)
                try authorization.validate(plan: recovery, snapshot: confirmed, currentScope: scope,
                                           currentGenerations: generations, at: clock.now())
                let evidence = OperationResumeEvidence(attemptID: before.attemptID, planVersion: plan.version,
                    currentGenerations: generations, at: clock.now(), checkpointDigest: plan.version.digest)
                let queued = try await commit(.transition(to: .queued, evidence: .localCheckpointResumable(evidence)), from: before,
                                              resources: .replace([original.resource]))
                start(request, original: original, snapshot: queued)
                return handle(queued)
            } catch {
                running.remove(id)
                throw error
            }
        } catch {
            await pipeline.release(original.lease)
            throw error
        }
    }

    private func start(_ request: SigningExportRequest, original: Original, snapshot: OperationSnapshot) {
        running.insert(snapshot.operationID)
        Task { await execute(request, original: original, initial: snapshot) }
    }

    private func execute(_ request: SigningExportRequest, original: Original, initial: OperationSnapshot) async {
        let plan = initial.plan
        let id = initial.operationID
        var stage: Stage?
        var package: Package?
        var packageLease: ArtifactLease?
        var handoffStarted = false
        do {
            let queued: OperationSnapshot
            if initial.state == .created {
                let evidence = OperationPlanAdmissionEvidence(requestID: plan.requestID, version: plan.version,
                                                             disposition: .accepted, at: clock.now())
                queued = try await commit(.transition(to: .queued, evidence: .planAdmitted(evidence)), from: initial)
            } else {
                queued = initial
            }
            try await checkContext(plan, operation: request.signingPlan.operation)
            let readiness = OperationReadinessEvidence(dependencies: .satisfied, conflictLock: .satisfied,
                preconditions: .satisfied, currentGenerations: generations, at: clock.now())
            let working = try await commit(.transition(to: .running, evidence: .readiness(readiness)), from: queued)
            let staged = try await pipeline.stage(original, working)
            stage = staged
            try staged.lease.validate(operation: request.signingPlan.operation, context: plan.context, at: clock.now())
            guard staged.lease.source == original.lease.artifact, staged.lease.manifestID == original.manifest.id,
                  case .file(let stageFile) = staged.resource.reference, stageFile.id == staged.lease.id,
                  stageFile.operation == request.signingPlan.operation, stageFile.scope == scope,
                  stageFile.generations == generations, stageFile.revision == 1,
                  staged.resource.key.partition.family == .artifactFiles,
                  staged.resource.key != original.resource.key else {
                throw failure(.integrityFailure, id)
            }
            _ = try await active(working)
            let prepared = try await pipeline.customize(request.customizationPlan, staged.lease)
            guard prepared.stageID == staged.lease.id, prepared.operation == request.signingPlan.operation,
                  prepared.sourceArtifactID == original.lease.artifact.id,
                  prepared.sourceManifestID == original.manifest.id,
                  prepared.planDigest == request.customizationPlan.digest else {
                throw failure(.integrityFailure, id)
            }
            _ = try await phase(.customized, from: working)
            let signed = try await pipeline.sign(request.signingPlan, prepared.resultingStage, verification)
            _ = try await phase(.signed, from: working)
            try validateSigned(signed, request: request)
            let report = try await pipeline.verify(signed.artifact, verification)
            try validateReport(report, for: signed.artifact, operation: id)
            _ = try await phase(.verified, from: working)
            let preparedPackage = try await pipeline.package(signed.recording(report), request.exportPolicy, verification)
            packageLease = preparedPackage.lease
            try validateResource(preparedPackage.resource, for: preparedPackage.lease, request: request)
            try validateReport(preparedPackage.report, for: preparedPackage.lease.artifact, operation: id)
            guard preparedPackage.resource.key != original.resource.key,
                  preparedPackage.lease.artifact.id != original.lease.artifact.id,
                  preparedPackage.signedInput == signed.artifact.id,
                  preparedPackage.format == request.exportPolicy.format else { throw failure(.integrityFailure, id) }
            package = preparedPackage
            _ = try await phase(.packaged, from: working,
                                resources: .replace([original.resource, staged.resource, preparedPackage.resource]))
            let cleaning = try await phase(.cleaning, from: working)
            try await staged.retire(cleaning, [original.resource, preparedPackage.resource])
            stage = nil
            let resources = JournalOperationResourceUpdate.replace([original.resource, preparedPackage.resource])
            let transferring = try await phase(.transferring, from: working, resources: resources)
            let effect = EffectID(rawValue: UUID())
            let digest = preparedPackage.lease.artifact.id.digest.digest
            let intent = OperationEffectIntent(operationID: id, effectID: effect, attemptID: transferring.attemptID,
                planVersion: plan.version, kind: .artifactWrite, scope: scope, generations: generations,
                subjectIDs: [.artifact(preparedPackage.lease.artifact.id)], desiredDigest: digest,
                deadline: plan.deadline, requiresObservation: true)
            let intended = try await commit(.effectIntended(intent, at: clock.now()), from: transferring)
            try await checkContext(plan, operation: request.signingPlan.operation)
            let submitted = try await commit(.effectSubmitted(effectID: effect, attemptID: intended.attemptID, at: clock.now()),
                                             from: intended)
            handoffStarted = true
            _ = try await active(submitted)
            let receipt = try await pipeline.handoff(preparedPackage, request.exportPolicy, effect)
            try await checkContext(plan, operation: request.signingPlan.operation)
            guard receipt.confirmsArtifactHandoff(preparedPackage.lease, effect: effect, digest: digest) else {
                throw failure(.unknownOutcome, id)
            }
            let observation = Observation(id: .init(rawValue: UUID()), operationID: id, effectID: effect, scope: scope,
                generations: generations, serviceGeneration: receipt.serviceGeneration, subjectIDs: receipt.subjectIDs,
                observedAt: receipt.recordedAt, evidence: .init(level: receipt.evidence.level,
                                                               expectedDigest: digest, actualDigest: digest))
            let checked = try await snapshot(id)
            guard checked.attemptID == working.attemptID else { throw failure(.staleGeneration, id) }
            let acknowledged = try await commit(.effectAcknowledged(receipt, attemptID: checked.attemptID), from: checked)
            let observed = try await commit(.effectObserved(observation, attemptID: checked.attemptID), from: acknowledged)
            let outcome = OperationCommitReceipt(operationID: id, attemptID: observed.attemptID, planVersion: plan.version,
                observedEffectIDs: [effect], outcomeDigest: digest, committedAt: wallTime())
            _ = try await commit(.transition(to: .succeeded, evidence: .committed(outcome, at: clock.now())),
                                 from: observed, resources: resources)
        } catch {
            await finishAfterError(error, id: id, attempt: initial.attemptID, stage: stage,
                                   original: original, package: package, handoffStarted: handoffStarted)
        }
        if let packageLease { await pipeline.release(packageLease) }
        await pipeline.release(original.lease)
        cancellationRequests.remove(id)
        running.remove(id)
    }

    private func finishAfterError(_ error: Error, id: OperationID, attempt: AttemptID, stage: Stage?,
                                  original: Original, package: Package?, handoffStarted: Bool) async {
        do {
            var before = try await snapshot(id)
            guard before.attemptID == attempt, !before.state.isTerminal else { return }
            let reported = (error as? Failure) ?? failure(.backendFailure, id)
            if before.hasUnresolvedEffects || handoffStarted || reported.effectCertainty == .unknown
                || reported.effectCertainty == .partial {
                if before.state == .running || before.state == .cancelling {
                    _ = try await commit(.transition(to: .recoveryRequired, evidence: .uncertainOutcome(
                        before.hasUnresolvedEffects ? .effectOutcomeUnknown : .commitOutcomeUnknown)), from: before)
                }
                return
            }
            if let stage {
                let cleaning = try await commit(.phaseUpdated(.cleaning), from: before)
                try await stage.retire(cleaning, [original.resource] + (package.map { [$0.resource] } ?? []))
                before = try await snapshot(id)
                guard before.attemptID == attempt else { return }
            }
            let disposition: OperationEventPayload
            switch before.state {
            case .cancelling:
                disposition = .transition(to: .cancelled, evidence: .callsDrained)
            case .created:
                disposition = .transition(to: .failed, evidence: .invalidPlan(reported))
            case .queued:
                disposition = .transition(to: .failed, evidence: .planInvalidated(reported))
            case .running:
                disposition = .transition(to: .failed, evidence: .knownFailure(reported))
            default:
                return
            }
            _ = try await commit(disposition, from: before)
        } catch {
            // Keep the durable resource bindings if a cleanup or its checkpoint was uncertain.
            // If readback is unavailable, the original committed row still owns recovery.
            if let current = try? await snapshot(id), current.attemptID == attempt,
               current.state == .running || current.state == .cancelling {
                _ = try? await commit(.transition(to: .recoveryRequired, evidence: .uncertainOutcome(
                    current.hasUnresolvedEffects ? .effectOutcomeUnknown : .commitOutcomeUnknown)), from: current)
            }
        }
    }

    private func active(_ expected: OperationSnapshot) async throws -> OperationSnapshot {
        let current = try await snapshot(expected.operationID)
        try await checkContext(expected.plan, operation: .init(operationID: expected.operationID,
            attemptID: expected.attemptID, requestID: expected.plan.requestID))
        guard current.attemptID == expected.attemptID, current.plan == expected.plan else {
            throw failure(.staleGeneration, expected.operationID)
        }
        guard current.state == .running, current.executionMode == .normal,
              !current.cancellationRequested, !cancellationRequests.contains(expected.operationID) else {
            throw failure(.cancelled, expected.operationID)
        }
        return current
    }

    private func phase(_ phase: OperationPhase, from expected: OperationSnapshot,
                       resources: JournalOperationResourceUpdate = .unchanged) async throws -> OperationSnapshot {
        try await commit(.phaseUpdated(phase), from: active(expected), resources: resources)
    }

    private func commit(_ payload: OperationEventPayload, from before: OperationSnapshot,
                        resources: JournalOperationResourceUpdate = .unchanged) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                                   expectedRevision: before.revision, payload: payload)
        let committed = try reducer.reduce(before, event)
        let envelope = try CommittedOperationEvent(before: before, event: event, committedSnapshot: committed)
        let command: JournalCommand = committed.state.isTerminal
            ? .commitOutcome(event: envelope, installedState: nil)
            : .transition(before: before, event: event, committedSnapshot: committed)
        let metadata = try JournalRecoveryMetadata(operationResources: resources, eventResources: .resourceFree)
        let receipt = try await journal(command, .artifacts, metadata)
        switch receipt.outcome {
        case .transitioned(let actual), .outcomeCommitted(let actual, nil):
            guard actual == envelope, receipt.owner == .artifacts else { break }
            return committed
        case .unknown(let failure):
            throw failure
        default:
            break
        }
        throw failure(.integrityFailure, before.operationID)
    }

    private func find(_ id: OperationID) async throws -> OperationSnapshot? {
        let receipt: JournalReceipt
        do {
            receipt = try await journal(.read(id, scope: scope, generations: generations, after: .init(rawValue: 0)),
                                        .artifacts, nil)
        } catch let error as Failure where error.code == .invalidInput {
            return nil
        }
        switch receipt.outcome {
        case .snapshot(let value):
            guard receipt.owner == .artifacts, value.plan.kind == .signExport, value.operationID == id,
                  value.scope == scope, value.generations == generations else { break }
            return value
        case .unknown(let failure):
            throw failure
        default:
            break
        }
        throw failure(.integrityFailure, id)
    }

    private func proposal(for snapshot: OperationSnapshot, action: RecoveryPlanAction,
                          checkpoint: ByStoreDomain.SHA256Digest? = nil) async throws -> RecoveryPlan {
        let now = clock.now()
        let unresolved = snapshot.effects.filter(\.isUnresolved)
        let plan = try RecoveryPlan(id: UUID(), snapshot: snapshot, currentScope: scope, currentGenerations: generations,
            action: action, checkpointDigest: checkpoint, effectIDs: Set(unresolved.map(\.intent.effectID)),
            observations: unresolved.compactMap(\.observation), receipts: unresolved.compactMap(\.receipt),
            expiresAt: .init(instant: .init(uptimeNanoseconds: now.uptimeNanoseconds
                + min(UInt64.max - now.uptimeNanoseconds, 60_000_000_000))), issuedAt: now)
        let receipt = try await journal(.saveRecoveryProposal(plan), .artifacts, nil)
        if case .recoveryStored(let stored) = receipt.outcome, stored == plan, receipt.owner == .artifacts { return plan }
        if case .unknown(let failure) = receipt.outcome { throw failure }
        throw failure(.integrityFailure, snapshot.operationID)
    }

    private func duplicate(_ snapshot: OperationSnapshot, plan: OperationPlan) throws -> OperationHandle {
        guard snapshot.plan == plan else { throw failure(.conflictingIdentity, plan.operationID) }
        return handle(snapshot)
    }

    private func handle(_ snapshot: OperationSnapshot) -> OperationHandle {
        OperationHandle(operationID: snapshot.operationID, cursor: snapshot.revision)
    }

    private func operationPlan(_ request: SigningExportRequest, key: RequestID) throws -> OperationPlan {
        let signing = request.signingPlan
        let id = signing.operation.operationID
        guard signing.context.scope == scope, signing.context.generations == generations,
              signing.operation.requestID == key, signing.operation.parentOperationID == nil,
              request.customizationPlan.operation == signing.operation else { throw failure(.userRejected, id) }
        return try OperationPlan(kind: .signExport, context: signing.context, requestID: key,
                                 version: SigningExportPlanIdentity.version(for: request, verification: verification),
                                 deadline: request.exportPolicy.deadline)
    }

    private func checkContext(_ plan: OperationPlan, operation: OperationIdentity) async throws {
        if Task.isCancelled { throw failure(.cancelled, plan.operationID) }
        guard try await current(operation) == plan.context else { throw failure(.staleGeneration, plan.operationID) }
        if Task.isCancelled { throw failure(.cancelled, plan.operationID) }
        guard !plan.deadline.isExpired(at: clock.now()), !plan.context.isExpired(at: wallTime()) else {
            throw failure(.deadlineExceeded, plan.operationID)
        }
    }

    private func validateOriginal(_ original: Original, request: SigningExportRequest) throws {
        try validateResource(original.resource, for: original.lease, request: request)
        guard original.lease.artifact == request.originalArtifact,
              original.manifest.artifactID == request.originalArtifact.id,
              original.manifest.id == request.signingPlan.manifestID else {
            throw failure(.integrityFailure, request.signingPlan.operation.operationID)
        }
    }

    private func validateResource(_ resource: RecoveryResource, for lease: ArtifactLease, request: SigningExportRequest) throws {
        let operation = request.signingPlan.operation
        try lease.validate(operation: operation, scope: scope, generations: generations, at: clock.now())
        guard case .file(let file) = resource.reference,
              resource.key.partition.family == .artifactFiles,
              file.scope == scope, file.generations == generations,
              file.id == lease.artifact.storageReferenceID, file.digest == lease.artifact.id.digest.digest,
              file.byteCount == lease.artifact.byteCount, file.revision > 1 else {
            throw failure(.integrityFailure, operation.operationID)
        }
    }

    private func validateSigned(_ signed: SigningArtifact, request: SigningExportRequest) throws {
        let plan = request.signingPlan
        guard signed.operation == plan.operation,
              signed.parentArtifactID == plan.sourceArtifactID, signed.inputManifestID == plan.manifestID,
              signed.certificateID == plan.identitySelection.signingKey.certificateID,
              signed.profileBindings == plan.profileBindings, signed.signingPlanDigest == plan.artifactPlanDigest else {
            throw failure(.integrityFailure, plan.operation.operationID)
        }
    }

    private func validateReport(_ report: VerificationReport, for artifact: ArtifactRef, operation: OperationID) throws {
        guard report.artifactID == artifact.id, report.manifestID == artifact.manifestID,
              report.policyRevision == verification.revision, report.requiredDimensions == verification.requiredDimensions,
              report.satisfiesPolicy, !report.hasFailure else { throw failure(.integrityFailure, operation) }
    }

    private func failure(_ code: FailureCode, _ id: OperationID) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .artifact, code: code,
            phase: .validating, retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none), operationID: id, scope: scope)
    }
}

private struct SigningExportPlanIdentity {
    private let encoder: JSONEncoder
    private var hash = SHA256()

    private init() {
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
    }

    static func version(for request: SigningExportRequest, verification: VerificationPolicy) throws -> OperationPlanVersion {
        var binding = Self()
        let plan = request.signingPlan
        let identity = plan.identitySelection
        try binding.add("com.bystore.sign-export.v1")
        try binding.add(plan.operation)
        try binding.add(plan.context)
        try binding.add(request.originalArtifact.id)
        try binding.add(request.originalArtifact.storageReferenceID)
        try binding.add(request.originalArtifact.byteCount)
        try binding.add(request.originalArtifact.manifestID)
        try binding.add(plan.manifestID)
        try binding.add(plan.artifactPlanDigest)
        try binding.add(plan.enginePolicyRevision)
        try binding.add(plan.profileSet.revision)
        try binding.add(plan.profileSet.planRevision)
        try binding.add(plan.profileBindings.count)
        for profile in plan.profileBindings {
            try binding.add(profile.targetPath.rawValue)
            try binding.add(profile.profileID)
        }
        try binding.add(identity.identityID)
        try binding.add(identity.signingKey)
        try binding.add(identity.keyOwner)
        try binding.add(identity.keyGenerations)
        try binding.add(identity.policy.use.rawValue)
        try binding.add(identity.policy.requiresTrustedIssuer)
        try binding.add(identity.policy.requiresPositiveRevocationEvidence)
        try binding.add(identity.policy.maximumRevocationEvidenceAgeSeconds)
        try binding.add(request.customizationPlan.revision)
        try binding.add(request.customizationPlan.digest)
        try binding.add(request.customizationPlan.changes.count)
        for change in request.customizationPlan.changes { try binding.addChange(change) }
        try binding.add(request.exportPolicy.recipientID)
        try binding.add(request.exportPolicy.destination.rawValue)
        try binding.add(request.exportPolicy.format.rawValue)
        try binding.add(request.exportPolicy.explicitConsent)
        try binding.add(request.exportPolicy.deadline.instant.uptimeNanoseconds)
        try binding.add(verification.revision)
        try binding.add(verification.requiredDimensions.map(\.rawValue).sorted())
        return .init(revision: 1, digest: try .init(bytes: Data(binding.hash.finalize())))
    }

    private mutating func add<T: Encodable>(_ value: T) throws {
        let data = try encoder.encode(value)
        var length = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
        hash.update(data: data)
    }

    private mutating func addChange(_ change: CustomizationChange) throws {
        switch change {
        case .removeExtension(let path):
            try add("remove-extension")
            try add(path.rawValue)
        case .setDisplayName(let path, let value):
            try add("display-name")
            try add(path.rawValue)
            try add(value)
        case .applyPropertyList(let path, let override):
            try add("property-list")
            try add(path.rawValue)
            try add(override.bundleIdentifier)
            try addPropertyList(.dictionary(override.values))
        case .replaceIcon(let path, let digest):
            try add("replace-icon")
            try add(path.rawValue)
            try add(digest)
        }
    }

    private mutating func addPropertyList(_ value: M08PropertyListValue) throws {
        switch value {
        case .string(let value):
            try add("string")
            try add(value)
        case .boolean(let value):
            try add("boolean")
            try add(value)
        case .integer(let value):
            try add("integer")
            try add(value)
        case .real(let value):
            try add("real")
            try add(value)
        case .date(let value):
            try add("date")
            try add(value)
        case .data(let value):
            try add("data")
            try add(value)
        case .array(let values):
            try add("array")
            try add(values.count)
            for value in values { try addPropertyList(value) }
        case .dictionary(let values):
            try add("dictionary")
            try add(values.count)
            for (key, value) in values.sorted(by: { $0.key < $1.key }) {
                try add(key)
                try addPropertyList(value)
            }
        }
    }
}
