import ByStoreDomain
import Foundation

/// M11's profile-only path. M07 owns profile preparation, M10 owns installation
/// and independent inventory, and M17 owns progress and installed-state CAS.
public actor ProfileOnlyRenewal {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let plan: AppPlan
        public let previous: InstalledApplicationRecord
        public let journal: OperationSnapshot

        public init(plan: AppPlan, previous: InstalledApplicationRecord, journal: OperationSnapshot) throws {
            guard case .profileRefresh = plan.command, plan.provisionPlan != nil,
                  plan.expectedInstalledApplications.count == 1, let expected = plan.expectedInstalledApplications.first,
                  previous.installedApplicationID == expected.installedApplicationID, previous.key == expected.key,
                  previous.revision == expected.revision, previous.scope == plan.selection.scope,
                  plan.operationPlan == journal.plan, plan.attemptID == journal.attemptID,
                  journal.state == .running, journal.effects.isEmpty, !journal.cancellationRequested else {
                throw renewalFailure(.invalidInput, plan)
            }
            self.plan = plan
            self.previous = previous
            self.journal = journal
        }
        public var debugDescription: String { "ProfileOnlyRenewal.Request(<redacted>)" }
    }

    public struct Delivery: Sendable {
        public let candidate: ProfileCandidate
        public let binding: InstalledProfileBinding
        public let command: DeviceCommand
        public let lease: DeviceLease
        public let effect: EffectIntent
        public init(candidate: ProfileCandidate, binding: InstalledProfileBinding, command: DeviceCommand,
                    lease: DeviceLease, effect: EffectIntent) {
            self.candidate = candidate
            self.binding = binding
            self.command = command
            self.lease = lease
            self.effect = effect
        }
    }

    /// The preparation owner supplies its actual M07 set and protected inputs.
    /// No profile is inferred from dictionary ordering or an unverified status.
    public struct Prepared: Sendable {
        public let profiles: ProfileSet
        public let deliveries: [Delivery]
        public init(profiles: ProfileSet, deliveries: [Delivery]) {
            self.profiles = profiles
            self.deliveries = deliveries
        }
    }

    public struct Confirmation: Sendable, CustomDebugStringConvertible {
        public let binding: InstalledProfileBinding
        public let profile: ProvisioningProfile
        public let receipt: EffectReceipt
        public let observation: Observation
        public var debugDescription: String { "ProfileConfirmation(<redacted>)" }
    }

    public struct Recovery: Sendable, CustomDebugStringConvertible {
        public let journal: OperationSnapshot
        public let confirmed: [Confirmation]
        public let pending: Delivery?
        public let result: DeviceObservation?
        public let primary: Failure
        public let cleanup: Failure?
        public let cleanupPending: [Delivery]
        public let recordingFailure: Failure?
        public let publication: CommittedOperationEvent?
        public let installed: AppInstalledStateSnapshot?
        public var debugDescription: String { "ProfileRenewalRecovery(<redacted>)" }
    }

    public enum Result: Sendable, CustomDebugStringConvertible {
        case committed(CommittedOperationEvent, AppInstalledStateSnapshot, [Confirmation])
        case recoveryRequired(Recovery)
        public var debugDescription: String { "ProfileOnlyRenewal.Result(<redacted>)" }
    }

    public typealias Prepare = @Sendable (Request) async throws -> Prepared
    public typealias Current = @Sendable (Request) async throws -> Void
    public typealias Perform = @Sendable (Delivery, OperationEffect) async throws -> DeviceObservation
    public typealias Persist = @Sendable (JournalCommand) async throws -> JournalReceipt
    public typealias Publish = @Sendable (CommittedOperationEvent, AppInstalledStateSnapshot) async throws -> JournalReceipt

    private let prepare: Prepare
    private let current: Current
    private let perform: Perform
    private let drain: @Sendable (Delivery) async throws -> Void
    private let persist: Persist
    private let publish: Publish
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var consumed = false
    private var pendingInstallation = false

    public init(prepare: @escaping Prepare, current: @escaping Current, perform: @escaping Perform,
                drain: @escaping @Sendable (Delivery) async throws -> Void, persist: @escaping Persist,
                publish: @escaping Publish, clock: any MonotonicClock, date: @escaping @Sendable () -> Date) {
        self.prepare = prepare
        self.current = current
        self.perform = perform
        self.drain = drain
        self.persist = persist
        self.publish = publish
        self.clock = clock
        self.date = date
    }

    public func execute(_ request: Request) async throws -> Result {
        let deferred = try await deferInstallation(request)
        return try await deferred.resume({})
    }

    /// M14 may group already prepared profiles. Only this owner releases or
    /// installs the transferred leases, including when a group is interrupted.
    struct Deferred: Sendable {
        let ready: Bool
        let resume: @Sendable (@Sendable () async throws -> Void) async throws -> Result
    }

    func deferInstallation(_ request: Request) async throws -> Deferred {
        guard !consumed else { throw renewalFailure(.unavailable, request.plan) }
        consumed = true
        var prepared: Prepared?
        var failure: Failure?
        do {
            try await check(request)
            let batch = try await prepare(request)
            prepared = batch
            try await check(request)
            try validate(batch, request)
        } catch { failure = normalized(error, request, uncertain: false) }
        pendingInstallation = true
        return Deferred(ready: failure == nil) { [self, prepared, failure] admission in
            try await install(request, prepared: prepared, failure: failure, admission: admission)
        }
    }

    private func install(_ request: Request, prepared: Prepared?, failure: Failure?,
                         admission: @Sendable () async throws -> Void) async throws -> Result {
        guard pendingInstallation else { throw renewalFailure(.duplicateIdentity, request.plan) }
        pendingInstallation = false
        var state = request.journal
        var confirmed: [Confirmation] = []
        var pending: Delivery?
        var reply: DeviceObservation?
        var cleanup: Failure?
        let resources = prepared?.deliveries ?? []
        var drained = Set<UUID>()
        var cleanupPending: [Delivery] = []
        var publication: CommittedOperationEvent?
        var installed: AppInstalledStateSnapshot?
        do {
            if let failure { throw failure }
            try await check(request)
            try await admission()
            let ordered = resources.sorted { $0.binding.target.path.rawValue < $1.binding.target.path.rawValue }
            for delivery in ordered {
                state = try await apply(.effectIntended(assignmentIntent(delivery, request), at: clock.now()), state)
            }
            for delivery in ordered {
                try await check(request)
                try delivery.command.validate(lease: delivery.lease, effect: delivery.effect, currentScope: state.scope,
                                              currentGenerations: state.generations, at: clock.now())
                state = try await apply(.effectSubmitted(effectID: delivery.effect.effectID, attemptID: state.attemptID, at: clock.now()), state)
                guard let effect = state.effects.first(where: { $0.intent == assignmentIntent(delivery, request) }) else {
                    throw renewalFailure(.integrityFailure, request.plan, uncertain: true)
                }
                try await check(request)
                try await admission()
                pending = delivery
                let started = date()
                // The device service observes profiles. M11 separately attributes the
                // assignment to its frozen installed slot using the validated M07 binding.
                let submitted = try OperationEffect(restoring: delivery.effect, status: effect.status,
                    certainty: effect.certainty, receipt: nil, observation: nil)
                let result = try await perform(delivery, submitted)
                reply = result
                try result.validate(for: delivery.effect, currentScope: state.scope, currentGenerations: state.generations)
                guard case .effect(let receipt) = result.result,
                      receipt.serviceGeneration == delivery.lease.serviceGeneration,
                      receipt.recordedAt >= started, receipt.recordedAt <= date(),
                      receipt.certainty == .confirmed, receipt.evidence.level == .independentlyObserved,
                      result.evidence == .readBackVerified else { throw renewalFailure(.unknownOutcome, request.plan, uncertain: true) }
                let digest = delivery.binding.profileID.digest
                guard receipt.evidence.expectedDigest == digest, receipt.evidence.actualDigest == digest else {
                    throw renewalFailure(.integrityFailure, request.plan, uncertain: true)
                }
                let attributed = EffectReceipt(operationID: receipt.operationID, effectID: receipt.effectID,
                    scope: receipt.scope, generations: receipt.generations, serviceGeneration: receipt.serviceGeneration,
                    subjectIDs: effect.intent.subjectIDs, recordedAt: receipt.recordedAt,
                    certainty: receipt.certainty, evidence: receipt.evidence)
                state = try await apply(.effectAcknowledged(attributed, attemptID: state.attemptID), state)
                let observation = Observation(id: .init(UUID()), operationID: state.operationID, effectID: receipt.effectID,
                    scope: state.scope, generations: state.generations, serviceGeneration: receipt.serviceGeneration,
                    subjectIDs: effect.intent.subjectIDs, observedAt: receipt.recordedAt, evidence: receipt.evidence)
                state = try await apply(.effectObserved(observation, attemptID: state.attemptID), state)
                confirmed.append(.init(binding: delivery.binding, profile: delivery.candidate.profile,
                                       receipt: receipt, observation: observation))
                pending = nil
                drained.insert(delivery.lease.id)
                do { try await drain(delivery) }
                catch {
                    cleanupPending.append(delivery)
                    cleanup = normalized(error, request, uncertain: true)
                    throw cleanup!
                }
                try await check(request)
                reply = nil
            }
            let record = try project(request.previous, confirmed: confirmed, at: date())
            installed = try .init(operationID: state.operationID, scope: state.scope, generations: state.generations,
                key: record.key, presence: .present, currentRecord: record, lastKnownGoodRecord: request.previous,
                observedAt: date(), evidence: .init(level: .independentlyObserved))
            let completion = OperationCommitReceipt(operationID: state.operationID, attemptID: state.attemptID,
                planVersion: state.plan.version, observedEffectIDs: Set(confirmed.map(\.receipt.effectID)),
                outcomeDigest: state.plan.version.digest, committedAt: date())
            let event = OperationEvent(operationID: state.operationID, attemptID: state.attemptID, expectedRevision: state.revision,
                payload: .transition(to: .succeeded, evidence: .committed(completion, at: clock.now())))
            let terminal = try OperationReducer().reduce(state, event)
            let envelope = try CommittedOperationEvent(before: state, event: event, committedSnapshot: terminal)
            publication = envelope
            try await check(request)
            let saved = try await publish(envelope, installed!)
            try require(saved, scope: state.scope, generations: state.generations, operation: state.operationID)
            guard saved.outcome == .outcomeCommitted(envelope, installedState: installed!) else {
                throw renewalFailure(.unknownOutcome, request.plan, uncertain: true)
            }
            return .committed(envelope, installed!, confirmed)
        } catch {
            let primary = normalized(error, request, uncertain: state.hasUnresolvedEffects || !confirmed.isEmpty)
            // Preparation transferred these exact leases to the batch. Close
            // unused leases too, and never retry a release that already failed.
            for delivery in resources where !drained.contains(delivery.lease.id) {
                drained.insert(delivery.lease.id)
                do { try await drain(delivery) }
                catch {
                    cleanupPending.append(delivery)
                    if cleanup == nil { cleanup = normalized(error, request, uncertain: true) }
                }
            }
            var recording: Failure?
            do {
                let reason: OperationRecoveryReason = state.hasUnresolvedEffects ? .effectOutcomeUnknown : .commitOutcomeUnknown
                state = try await apply(.transition(to: .recoveryRequired, evidence: .uncertainOutcome(reason)), state)
            } catch { recording = normalized(error, request, uncertain: true) }
            return .recoveryRequired(.init(journal: state, confirmed: confirmed, pending: pending, result: reply,
                primary: primary, cleanup: cleanup, cleanupPending: cleanupPending,
                recordingFailure: recording, publication: publication, installed: installed))
        }
    }

    private func validate(_ prepared: Prepared, _ request: Request) throws {
        let plan = request.plan
        guard let provisioning = plan.provisionPlan else { throw renewalFailure(.invalidInput, plan) }
        let authorization = provisioning.authorization
        let paths = Set(authorization.targets.map(\.path))
        let deliveries = prepared.deliveries
        guard !deliveries.isEmpty, deliveries.count <= ProvisionRequest.maximumTargets,
              deliveries.count == paths.count, Set(deliveries.map { $0.binding.target.path }) == paths,
              Set(deliveries.map(\.effect.effectID)).count == deliveries.count,
              prepared.profiles.scope == authorization.scope, prepared.profiles.operation == plan.identity,
              prepared.profiles.planRevision == authorization.planRevision else { throw renewalFailure(.staleGeneration, plan) }
        let validation = try ProfileValidation.evaluate(prepared.profiles, against: authorization, at: date())
        guard validation.isAuthorized else { throw renewalFailure(.userRejected, plan) }
        for item in deliveries {
            guard let target = authorization.targets.first(where: { $0.path == item.binding.target.path }),
                  target == item.binding.target, item.candidate.operation == plan.identity,
                  item.candidate.profile == prepared.profiles.profile(for: target.path),
                  item.binding.scope == authorization.scope, item.candidate.scope == authorization.scope,
                  item.binding.application == request.previous.key, item.binding.device == authorization.expectedDevice,
                  item.candidate.target == target, item.binding.profileID == item.candidate.profileID,
                  item.binding.profileUUID == item.candidate.profile.profileUUID,
                  item.binding.identity == authorization.identity,
                  request.previous.signer?.identityID == item.binding.identity.identityID,
                  request.previous.signer?.signingKey == item.binding.identity.signingKey,
                  case .installProfile(let device, let profile, _) = item.command,
                  device == request.previous.key.deviceID, profile == item.binding.profileID,
                  item.lease.operation == plan.identity, item.lease.scope == plan.selection.scope,
                  item.lease.generations == plan.selection.generations,
                  item.effect.operationID == plan.operationID, item.effect.attemptID == plan.attemptID,
                  item.effect.planVersion == plan.operationPlan.version else { throw renewalFailure(.staleGeneration, plan) }
            try item.candidate.validateForAssignment(to: target, scope: authorization.scope, at: date())
            try item.command.validate(lease: item.lease, effect: item.effect, currentScope: plan.selection.scope,
                                      currentGenerations: plan.selection.generations, at: clock.now())
        }
    }

    /// Logical app attribution is frozen before submission. The raw M10 receipt
    /// stays in Confirmation; only M11's exact M07 assignment projection gains
    /// the installed-slot subject. It asserts no application reinstall or launch.
    private func assignmentIntent(_ delivery: Delivery, _ request: Request) -> EffectIntent {
        let raw = delivery.effect
        return EffectIntent(operationID: raw.operationID, effectID: raw.effectID, attemptID: raw.attemptID,
            planVersion: raw.planVersion, kind: raw.kind, scope: raw.scope, generations: raw.generations,
            subjectIDs: raw.subjectIDs + [.installedApplication(request.previous.key)],
            desiredDigest: raw.desiredDigest, priorDigest: raw.priorDigest,
            deadline: raw.deadline, requiresObservation: raw.requiresObservation)
    }

    private func project(_ before: InstalledApplicationRecord, confirmed: [Confirmation], at observed: Date) throws -> InstalledApplicationRecord {
        let byPath = Dictionary(uniqueKeysWithValues: confirmed.map { ($0.binding.target.path, $0) })
        let main = byPath[before.mainBundlePath]
        let extensions = try before.extensions.map { ext in
            try InstalledExtensionRecord(path: ext.path, parentPath: ext.parentPath, originalBundleID: ext.originalBundleID,
                effectiveBundleID: ext.effectiveBundleID, profileID: byPath[ext.path]?.binding.profileID ?? ext.profileID,
                appGroups: ext.appGroups, version: ext.version)
        }
        var bindings = Dictionary(uniqueKeysWithValues: before.profileBindings.map { ($0.target.path, $0) })
        for item in confirmed { bindings[item.binding.target.path] = item.binding }
        let next = before.revision.rawValue.addingReportingOverflow(1)
        guard !next.overflow else { throw renewalProjectionFailure }
        return try InstalledApplicationRecord(installedApplicationID: before.installedApplicationID, key: before.key,
            revision: .init(rawValue: next.partialValue), scope: before.scope, mainBundlePath: before.mainBundlePath,
            originalMainBundleID: before.originalMainBundleID, extensions: extensions, appGroups: before.appGroups,
            releaseID: before.releaseID, artifactID: before.artifactID, manifestID: before.manifestID, signer: before.signer,
            profileBindings: Array(bindings.values), version: before.version, build: before.build, installedAt: before.installedAt,
            lastRefreshAt: main == nil ? before.lastRefreshAt : observed, expiresAt: main?.profile.expiresAt ?? before.expiresAt,
            activity: before.activity, evidence: .init(level: .independentlyObserved))
    }

    private func check(_ request: Request) async throws {
        try request.plan.validate(currentScope: request.plan.selection.scope,
            currentSelections: request.plan.selection.selectedApplications,
            currentConfigurationRevision: request.plan.selection.configurationRevision,
            currentGenerations: request.plan.selection.generations,
            currentInstalledRevisions: [request.previous.installedApplicationID: request.previous.revision],
            consumedDecisionIDs: [], at: clock.now())
        try await current(request)
        if Task.isCancelled { throw renewalFailure(.cancelled, request.plan) }
        guard !request.plan.selection.deadline.isExpired(at: clock.now()) else { throw renewalFailure(.deadlineExceeded, request.plan) }
    }

    private func apply(_ payload: OperationEventPayload, _ before: OperationSnapshot) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision, payload: payload)
        let next = try OperationReducer().reduce(before, event)
        let envelope = try CommittedOperationEvent(before: before, event: event, committedSnapshot: next)
        let saved = try await persist(.transition(before: before, event: event, committedSnapshot: next))
        try require(saved, scope: before.scope, generations: before.generations, operation: before.operationID)
        guard saved.outcome == .transitioned(envelope) else { throw renewalProjectionFailure }
        return next
    }

    private func require(_ receipt: JournalReceipt, scope: Scope, generations: ContextGenerations, operation: OperationID) throws {
        guard receipt.operationID == operation, receipt.owner == .appManagement,
              receipt.revision.scope == scope, receipt.revision.generations == generations else { throw renewalProjectionFailure }
        if case .unknown(let failure) = receipt.outcome { throw failure }
    }

    private func normalized(_ error: Error, _ request: Request, uncertain: Bool) -> Failure {
        let original = Failure.normalized(error, as: renewalFailure(.backendFailure, request.plan, uncertain: uncertain).classification)
        let classification = original.classification
        let bound = uncertain ? FailureClassification(domain: classification.domain, code: classification.code,
            phase: classification.phase, retry: .afterReconciliation, effectCertainty: .unknown,
            recoveryAction: .reconcileEffect) : classification
        return Failure(classification: bound, operationID: request.plan.operationID,
                       attemptID: request.plan.attemptID, scope: request.plan.selection.scope, backendCode: original.backendCode)
    }
}

private var renewalProjectionFailure: Failure {
    Failure(classification: .init(domain: .application, code: .integrityFailure, phase: .committing,
        retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
}

private func renewalFailure(_ code: FailureCode, _ plan: AppPlan, uncertain: Bool = false) -> Failure {
    Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
        code: code, phase: .observing, retry: uncertain ? .afterReconciliation : .never,
        effectCertainty: uncertain ? .unknown : .unavailable, recoveryAction: uncertain ? .reconcileEffect : .none),
        operationID: plan.operationID, attemptID: plan.attemptID, scope: plan.selection.scope)
}
