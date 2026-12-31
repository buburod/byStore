import ByStoreDomain
import Foundation

/// CON-M04 admission for one installation and account/attempt. The runtime registration holds
/// the actual leases and commit authority. This actor never stores ADI, writes M02 preferences
/// or starts network/native work on its own. An absent registration is explicitly unavailable.
public actor AnisettePreparationWorkflow: AnisettePreparationPort {
    private struct Prepared: Equatable {
        let preview: ProviderTransitionPreview
        let settings: ConfigSnapshot
        let registry: ConfigSnapshot
    }

    private let owner: ProviderStateOwner
    private let registry: AnisetteRegistryObservation
    private let decisions: any DecisionPort
    private let runtime: (any AnisettePreparationRuntime)?
    private let clock: any MonotonicClock
    private let descriptors: SettingDescriptorRegistry

    private var previewRequest: UUID?
    private var prepared: Prepared?
    private var transition: (id: UUID, state: ProviderTransitionState)?
    private var submitting = false
    private var transitionRecoveryFenced = false
    private var ownedLeases: [UUID: AnisetteLease] = [:]
    private var recoveryFencedLeases: Set<UUID> = []
    private var unreturnedAcquisitions: [OperationID: AnisetteRequest] = [:]
    private var reconcilingAcquisitions: [OperationID: UUID] = [:]
    private var releasingLeases: Set<UUID> = []
    private var acquiring = false

    private var executionFenced: Bool {
        transitionRecoveryFenced || !recoveryFencedLeases.isEmpty || !unreturnedAcquisitions.isEmpty
    }

    // One authority and one logical owner per workflow. Absence never resets these floors.
    private var lastStatus: ProviderRuntimeStatus?
    private var minimumGeneration: UInt64 = 0

    public init(
        owner: ProviderStateOwner, registry: AnisetteRegistryObservation,
        decisions: any DecisionPort,
        runtime: (any AnisettePreparationRuntime)?, clock: any MonotonicClock
    ) throws {
        self.owner = owner
        self.registry = registry
        self.decisions = decisions
        self.runtime = runtime
        self.clock = clock
        descriptors = try ProviderSettings.configurationRegistry()
    }

    public func observeRegistry() async throws -> AsyncStream<ProviderRegistryObservation> {
        try await registry.observe()
    }

    public func refreshRegistry(
        expected: ConfigSnapshotID, deadline: MonotonicDeadline
    ) async throws -> ProviderRegistryObservation {
        try await registry.refresh(expected: expected, deadline: deadline)
    }

    public func providerStatus(for scope: ProviderScope, selection: AnisetteSelection) async throws -> ProviderRuntimeStatus? {
        try await observedProviderStatus(for: scope, selection: selection)
    }

    public func activeProviderStatus(for scope: ProviderScope) async throws -> ProviderRuntimeStatus? {
        try await observedProviderStatus(for: scope, selection: nil)
    }

    private func observedProviderStatus(
        for scope: ProviderScope, selection: AnisetteSelection?
    ) async throws -> ProviderRuntimeStatus? {
        guard let status = try await readStatus(for: scope, selection: selection) else { return nil }
        try await verifyActiveRegistry(status)
        guard lastStatus?.revision == status.revision else { throw AnisettePreparationFailure.make(.staleGeneration) }
        return status
    }

    public func previewTransition(_ intent: ProviderTransitionIntent) async throws -> ProviderTransitionPreview {
        try check(intent)
        guard !submitting, !executionFenced else { throw AnisettePreparationFailure.make(.unavailable, intent: intent) }
        let id = UUID()
        previewRequest = id
        prepared = nil
        transition = nil
        let candidate = try await prepare(intent, id: id)
        guard previewRequest == id, !submitting, !executionFenced else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
        prepared = candidate
        transition = (id, .prepared(candidate.preview))
        return candidate.preview
    }

    public func transitionState(id: UUID) -> ProviderTransitionState? {
        transition?.id == id ? transition?.state : nil
    }

    public func submitTransition(
        _ preview: ProviderTransitionPreview, interaction: InteractionPolicy
    ) async throws -> ProviderTransitionState {
        let intent = preview.intent
        try check(intent)
        guard !submitting, !executionFenced, let prepared, prepared.preview == preview else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
        guard interaction == .foreground, let runtime, preview.status.isEligible else {
            throw AnisettePreparationFailure.make(.unavailable, intent: intent, phase: .awaitingDecision)
        }

        // Consume the staged preview before the first suspension. The decision, if needed, is
        // used inside this invocation only. No external API takes an approved DecisionID.
        self.prepared = nil
        submitting = true
        defer { submitting = false }
        var activation: ProviderActivation?
        var drainStarted = false
        var drainCompleted = false
        var commitStarted = false

        do {
            try await revalidate(prepared)
            let decisionID = try await confirm(prepared)
            try await revalidate(prepared)
            guard !acquiring else { throw AnisettePreparationFailure.make(.unavailable, intent: intent) }

            let admitted = ProviderActivation(preview: preview, decisionID: decisionID)
            activation = admitted
            transitionRecoveryFenced = true
            if preview.status.requiresDrain {
                transition = (preview.id, .draining)
                drainStarted = true
                try await runtime.drain(admitted)
                drainCompleted = true
                transition = (preview.id, .drained)
                try await revalidate(prepared)
            }

            // The runtime's single commit boundary independently compares all expected
            // identities and verifies the exact drain. This last read cannot replace its CAS.
            transition = (preview.id, .committing)
            commitStarted = true
            let receipt = try await runtime.activate(admitted)
            let revision = receipt.activatedScope.revision
            guard receipt.transitionID == preview.id, receipt.previousScope == intent.scope,
                  receipt.activatedScope.installationID == intent.scope.installationID,
                  receipt.activatedScope.owner == intent.scope.owner,
                  receipt.settingsID == intent.settingsID, receipt.registryID == intent.registryID,
                  revision.providerID == intent.selection.providerID,
                  revision.generation.rawValue > intent.scope.revision.generation.rawValue,
                  revision.generation.rawValue >= minimumGeneration,
                  (revision.providerID != intent.scope.providerID
                    || revision.configurationRevision.rawValue > intent.scope.revision.configurationRevision.rawValue) else {
                throw AnisettePreparationFailure.make(.unknownOutcome, intent: intent, phase: .committing, certainty: .unknown)
            }
            // A confirmed commit wins over cancellation of its observer.
            minimumGeneration = revision.generation.rawValue
            transitionRecoveryFenced = false
            return finish(preview.id, .committed(revision))
        } catch {
            let phase: FailurePhase = commitStarted ? .committing : (drainStarted ? .cleaning : .validating)
            let failure = AnisettePreparationFailure.normalize(
                error, intent: intent, phase: phase,
                certainty: (drainStarted || commitStarted) ? .unknown : .unavailable
            )
            // A thrown effectful call is not evidence that no effect occurred. The runtime may
            // use .unavailable only when it can prove that the boundary had no effect.
            if commitStarted, failure.effectCertainty != .unavailable {
                transitionRecoveryFenced = true
                return finish(preview.id, .recoveryRequired(failure))
            }
            if drainStarted, !drainCompleted, failure.effectCertainty != .unavailable {
                transitionRecoveryFenced = true
                return finish(preview.id, .recoveryRequired(failure))
            }
            if drainCompleted, let activation {
                do {
                    try await runtime.abandonDrain(activation)
                } catch {
                    let cleanupFailure = AnisettePreparationFailure.normalize(
                        error, intent: intent, phase: .cleaning, certainty: .unknown
                    )
                    transitionRecoveryFenced = true
                    return finish(preview.id, .cleanupRecoveryRequired(ProviderCleanupRecoveryFailure(
                        primaryFailure: failure, cleanupFailure: cleanupFailure
                    )))
                }
            }
            transitionRecoveryFenced = false
            if failure.code == .cancelled { return finish(preview.id, .cancelled(failure)) }
            if failure.code == .unavailable { return finish(preview.id, .unavailable(failure)) }
            if drainStarted && !drainCompleted { return finish(preview.id, .drainFailed(failure)) }
            return finish(preview.id, .failed(failure))
        }
    }

    /// The M04 acquisition entry used by a composed owner. Gate reports delivered to the UI
    /// can never be passed back as authorization. The runtime also checks the live gate at use.
    public func acquire(_ request: AnisetteRequest) async throws -> AnisetteLease {
        try validateAcquisition(request)
        guard !acquiring, let runtime else { throw AnisettePreparationFailure.make(.unavailable) }
        acquiring = true
        defer { acquiring = false }
        var acquired: AnisetteLease?
        var acquisitionDispatched = false
        do {
            guard let status = try await readStatus(for: request.scope, selection: nil),
                  status.isEligible else { throw AnisettePreparationFailure.make(.unavailable) }
            try await verifyActiveRegistry(status)
            guard lastStatus?.revision == status.revision else { throw AnisettePreparationFailure.make(.staleGeneration) }
            try validateAcquisition(request)
            acquisitionDispatched = true
            let lease = try await runtime.acquire(request, matching: status)
            acquired = lease
            try validateAcquisition(request)
            guard try await readStatus(for: request.scope, selection: nil) == status else {
                throw AnisettePreparationFailure.make(.staleGeneration)
            }
            try await verifyActiveRegistry(status)
            try validateAcquisition(request)
            guard lastStatus?.revision == status.revision else { throw AnisettePreparationFailure.make(.staleGeneration) }
            try lease.validate(request: request, currentScope: status.scope, at: clock.now())
            try validateAcquisition(request)
            ownedLeases[lease.leaseID] = lease
            return lease
        } catch {
            let primary = acquisitionFailure(
                error,
                request: request,
                certainty: acquired == nil && acquisitionDispatched ? .unknown : .unavailable
            )
            guard let acquired else {
                if acquisitionDispatched && primary.effectCertainty != .unavailable {
                    // An adapter that cannot return its exact lease must keep any partial resource
                    // under its own recovery authority. Block later execution until reconciled.
                    unreturnedAcquisitions[request.operation.operationID] = request
                    throw ProviderAcquisitionRecoveryFailure(primaryFailure: primary, operation: request.operation)
                }
                throw primary
            }
            do {
                try await runtime.release(acquired)
            } catch {
                let cleanup = AnisettePreparationFailure.normalize(
                    error, phase: .cleaning, certainty: .unknown
                )
                ownedLeases[acquired.leaseID] = acquired
                recoveryFencedLeases.insert(acquired.leaseID)
                throw ProviderCleanupRecoveryFailure(
                    primaryFailure: primary, cleanupFailure: cleanup, recoveryResourceID: acquired.leaseID
                )
            }
            throw primary
        }
    }

    /// Releases only the exact immutable lease returned by this workflow. A failed release keeps
    /// the lease registered so responsibility never leaves M04 on a partial or unknown result.
    public func release(_ lease: AnisetteLease) async throws {
        guard !releasingLeases.contains(lease.leaseID), ownedLeases[lease.leaseID] == lease,
              let runtime else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        releasingLeases.insert(lease.leaseID)
        defer { releasingLeases.remove(lease.leaseID) }
        do {
            try await runtime.release(lease)
            ownedLeases.removeValue(forKey: lease.leaseID)
            recoveryFencedLeases.remove(lease.leaseID)
        } catch {
            let failure = AnisettePreparationFailure.normalize(error, phase: .cleaning, certainty: .unknown)
            if failure.effectCertainty != .unavailable && failure.effectCertainty != .cancelled {
                recoveryFencedLeases.insert(lease.leaseID)
            }
            throw failure
        }
    }

    /// Explicitly reconciles cleanup of a lease whose rejected acquisition could not be released.
    /// The UUID is only a lookup key into M04's retained exact lease; it grants no authority by
    /// itself and no retry is initiated automatically.
    public func reconcileLeaseRelease(_ leaseID: UUID) async throws {
        guard recoveryFencedLeases.contains(leaseID), let lease = ownedLeases[leaseID] else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        try await release(lease)
    }

    /// Performs no automatic retry. The exact request must still be held by M04 and the runtime
    /// must confirm that no resource remains for that acquisition before its execution fence is
    /// removed.
    public func reconcileAcquisition(_ request: AnisetteRequest) async throws {
        let operationID = request.operation.operationID
        guard unreturnedAcquisitions[operationID] == request, let runtime else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        guard reconcilingAcquisitions[operationID] == nil else {
            throw AnisettePreparationFailure.make(.unavailable)
        }
        let ownerToken = UUID()
        reconcilingAcquisitions[operationID] = ownerToken
        defer {
            if reconcilingAcquisitions[operationID] == ownerToken {
                reconcilingAcquisitions.removeValue(forKey: operationID)
            }
        }
        do {
            try await runtime.reconcileAcquisition(request)
        } catch {
            throw acquisitionFailure(error, request: request, certainty: .unknown)
        }
        guard reconcilingAcquisitions[operationID] == ownerToken,
              unreturnedAcquisitions[operationID] == request else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        unreturnedAcquisitions.removeValue(forKey: operationID)
    }

    private func acquisitionFailure(
        _ error: any Error, request: AnisetteRequest, certainty: EffectCertainty
    ) -> Failure {
        let normalized = AnisettePreparationFailure.normalize(error, phase: .acquiring, certainty: certainty)
        return Failure(
            classification: normalized.classification,
            operationID: request.operation.operationID,
            attemptID: request.operation.attemptID,
            scope: try? request.scope.protectedStorageScope(),
            backendCode: normalized.backendCode
        )
    }

    private func verifyActiveRegistry(_ status: ProviderRuntimeStatus) async throws {
        guard case .remote(let rowID, _) = status.selection else { return }
        let saved = try await registry.readSaved()
        guard saved.id == status.registryID,
              let row = saved.providerRegistry?.entry(id: rowID),
              !row.isHidden, row.endpoint.digest == status.endpointDigest else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
    }

    private func validateAcquisition(_ request: AnisetteRequest) throws {
        try AnisettePreparationFailure.checkCancellation()
        guard !executionFenced else { throw AnisettePreparationFailure.make(.unavailable) }
        guard request.scope.revision.generation.rawValue >= minimumGeneration else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        try request.validate(currentScope: request.scope, at: clock.now())
    }

    private func readStatus(for scope: ProviderScope, selection: AnisetteSelection?) async throws -> ProviderRuntimeStatus? {
        try AnisettePreparationFailure.checkCancellation()
        guard scope.installationID == registry.installationID, scope.owner == owner else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        do {
            let result = try await runtime?.readStatus(for: scope, selection: selection)
            try AnisettePreparationFailure.checkCancellation()
            guard let result else { return nil }
            let generation = result.scope.revision.generation.rawValue
            guard result.scope == scope, generation >= minimumGeneration,
                  selection.map({ $0 == result.selection }) ?? (result.selection.providerID == scope.providerID) else {
                throw AnisettePreparationFailure.make(.staleGeneration)
            }
            if let lastStatus {
                let revision = result.revision.rawValue
                guard revision >= lastStatus.revision.rawValue,
                      revision != lastStatus.revision.rawValue
                        || (lastStatus.scope == result.scope && lastStatus.generations == result.generations
                            && (lastStatus.selection != result.selection || lastStatus == result)) else {
                    throw AnisettePreparationFailure.make(.staleGeneration)
                }
            }
            lastStatus = result
            minimumGeneration = generation
            return result
        } catch {
            throw AnisettePreparationFailure.normalize(error, phase: .observing)
        }
    }

    private func prepare(_ intent: ProviderTransitionIntent, id: UUID) async throws -> Prepared {
        try check(intent)
        let saved = try await registry.readSaved()
        try check(intent)
        guard saved.id == intent.registryID else { throw AnisettePreparationFailure.make(.staleGeneration, intent: intent) }
        let scope = try SettingScope(identity: intent.settingsID.scope, providerID: intent.selection.providerID)
        let settings = try await registry.readSnapshot(scope)
        try check(intent)
        guard settings.scope == scope, settings.id == intent.settingsID else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
        guard let status = try await readStatus(for: intent.scope, selection: intent.selection) else {
            throw AnisettePreparationFailure.make(.unavailable, intent: intent)
        }
        try check(intent)
        guard status.generations == intent.generations else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
        let local = try anisetteSetting("SET-068", in: settings, descriptors: descriptors)?.booleanValue
        guard local == (intent.selection.mode == .local) else {
            throw AnisettePreparationFailure.make(.invalidInput, intent: intent)
        }
        let disclosure: RemoteProviderDisclosure?
        if case .remote(let rowID, _) = intent.selection {
            let usesCustomEndpoint = try anisetteSetting("SET-004", in: settings, descriptors: descriptors)?.booleanValue == true
            let endpointID = usesCustomEndpoint ? "SET-008" : "SET-009"
            guard let selected = try anisetteSetting(endpointID, in: settings, descriptors: descriptors)?.stringValue,
                  let row = saved.providerRegistry?.entry(id: rowID), !row.isHidden,
                  try ProviderRegistryEndpoint(selected) == row.endpoint else {
                throw AnisettePreparationFailure.make(.unavailable, intent: intent)
            }
            disclosure = try RemoteProviderDisclosure(intent: intent, row: row, status: status)
        } else {
            disclosure = nil
        }
        // A newer registry snapshot arriving while we read M04/M02 invalidates the proposal.
        guard try await registry.readSaved() == saved else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
        try check(intent)
        guard lastStatus?.revision == status.revision else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
        return Prepared(
            preview: ProviderTransitionPreview(id: id, intent: intent, status: status, disclosure: disclosure),
            settings: settings, registry: saved
        )
    }

    private func revalidate(_ original: Prepared) async throws {
        let intent = original.preview.intent
        let current = try await prepare(intent, id: original.preview.id)
        guard current == original, current.preview.status.isEligible else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
    }

    private func confirm(_ prepared: Prepared) async throws -> DecisionID? {
        guard let disclosure = prepared.preview.disclosure else { return nil }
        let intent = prepared.preview.intent
        let request = try DecisionRequest(
            id: DecisionID(rawValue: UUID()), operationID: intent.operation.operationID,
            attemptID: intent.operation.attemptID, generations: intent.generations,
            deadline: intent.deadline, choices: [.approve, .reject]
        )
        transition = (prepared.preview.id, .awaitingConsent)
        let answer = try await decisions.request(
            ProviderConsentPrompt(request: request, disclosure: disclosure), interaction: .foreground
        )
        try check(intent)
        let context = DecisionValidationContext(
            operationID: intent.operation.operationID, attemptID: intent.operation.attemptID,
            generations: intent.generations
        )
        let choice: DecisionChoice
        do {
            choice = try request.validate(answer, in: context, at: clock.now())
        } catch DecisionValidationError.expired {
            throw AnisettePreparationFailure.make(.deadlineExceeded, intent: intent, phase: .awaitingDecision)
        } catch {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent, phase: .awaitingDecision)
        }
        guard choice == .approve else {
            throw AnisettePreparationFailure.make(.userRejected, intent: intent, phase: .awaitingDecision)
        }
        return request.id
    }

    private func check(_ intent: ProviderTransitionIntent) throws {
        try AnisettePreparationFailure.checkCancellation(intent)
        guard intent.scope.owner == owner, intent.scope.installationID == registry.installationID,
              intent.scope.revision.generation.rawValue >= minimumGeneration else {
            throw AnisettePreparationFailure.make(.staleGeneration, intent: intent)
        }
        guard !intent.deadline.isExpired(at: clock.now()) else {
            throw AnisettePreparationFailure.make(.deadlineExceeded, intent: intent)
        }
    }

    private func finish(_ id: UUID, _ state: ProviderTransitionState) -> ProviderTransitionState {
        transition = (id, state)
        return state
    }
}

enum AnisettePreparationFailure {
    static func checkCancellation(_ intent: ProviderTransitionIntent? = nil) throws {
        if Task.isCancelled { throw make(.cancelled, intent: intent) }
    }

    static func make(
        _ code: FailureCode, intent: ProviderTransitionIntent? = nil, phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable
    ) -> Failure {
        let recovery = certainty == .unknown || certainty == .partial
        return Failure(
            classification: FailureClassification(
                domain: code == .cancelled || code == .deadlineExceeded ? .cancellation
                    : (phase == .awaitingDecision ? .userInteraction : .authentication),
                code: code, phase: phase, retry: recovery ? .afterReconciliation : .newAttempt,
                effectCertainty: certainty, recoveryAction: recovery ? .reconcileEffect : .none
            ),
            operationID: intent?.operation.operationID, attemptID: intent?.operation.attemptID,
            scope: intent?.settingsID.scope
        )
    }

    static func normalize(
        _ error: any Error, intent: ProviderTransitionIntent? = nil, phase: FailurePhase,
        certainty: EffectCertainty = .unavailable
    ) -> Failure {
        if let failure = error as? Failure { return failure }
        let code: FailureCode = error is CancellationError ? .cancelled
            : (certainty == .unknown ? .unknownOutcome : .backendFailure)
        return make(code, intent: intent, phase: phase, certainty: certainty)
    }

    static func needsReconciliation(_ failure: Failure) -> Bool {
        failure.effectCertainty == .unknown || failure.effectCertainty == .partial
            || failure.code == .unknownOutcome || failure.code == .partialEffect
            || failure.recoveryAction == .reconcileEffect
    }
}
