import ByStoreDomain
import Foundation

/// A session registered by M10. The service port owns the native allocation,
/// dispatch and readback. The owner read supplies live scope and configuration.
struct MinimuxerSelection: Sendable, CustomDebugStringConvertible {
    typealias ReadOwner = @Sendable (DeviceRequestContext) async throws -> IDevicePairingSelection
    typealias ReadQualification = @Sendable (CapabilityRequest) async throws -> CapabilitySnapshot
    typealias Drain = @Sendable (DrainPolicy) async -> NativeCloseReceipt

    let revision: DeviceBackendRevision
    let session: NativeSessionBinding
    let generations: ContextGenerations
    let servicePort: any DeviceConnectivityPort
    let current: ReadOwner
    let qualification: ReadQualification
    let drain: Drain

    init(
        preference: M10GatewayBackendPreference,
        revision: DeviceBackendRevision,
        artifact: SHA256Digest,
        session: NativeSessionBinding,
        generations: ContextGenerations,
        servicePort: any DeviceConnectivityPort,
        current: @escaping ReadOwner,
        qualification: @escaping ReadQualification,
        drain: @escaping Drain
    ) throws {
        guard preference.rawValue == revision.identifier,
              artifact == session.backendArtifact,
              session.scope.deviceID != nil, generations.device != nil else {
            throw MinimuxerFailure.make(.invalidInput)
        }
        self.revision = revision
        self.session = session
        self.generations = generations
        self.servicePort = servicePort
        self.current = current
        self.qualification = qualification
        self.drain = drain
    }

    var debugDescription: String { "MinimuxerSelection(<redacted>)" }

    func readOwner(_ context: DeviceRequestContext, clock: any MonotonicClock) async throws -> IDevicePairingSelection {
        try context.validate(currentScope: session.scope, currentGenerations: generations, at: clock.now())
        let owner = try await MinimuxerFailure.read(context) { try await current(context) }
        try context.validate(
            currentScope: owner.request.scope, currentGenerations: owner.request.generations, at: clock.now()
        )
        guard owner.request == context, owner.session == session else {
            throw MinimuxerFailure.make(.staleGeneration, context)
        }
        guard owner.record.status == .authenticated else {
            throw MinimuxerFailure.make(.unavailable, context)
        }
        return owner
    }
}

/// Routes capabilities through the one selection supplied by M10. It retains
/// only the leases exposed by that selection. Durable selection, qualification,
/// service ownership and external effect evidence remain with their owners.
actor MinimuxerAdapter {
    private struct IssuedLease: Sendable {
        let value: DeviceLease
        let request: CapabilityRequest
        let owner: IDevicePairingSelection
    }

    private let clock: any MonotonicClock
    private var selected: MinimuxerSelection?
    private var leases: [UUID: IssuedLease] = [:]
    private var checkingLeases: Set<UUID> = []
    private var draining = false
    private var inFlight = 0
    private var drainWaiter: CheckedContinuation<Void, Never>?

    init(preferred: IDeviceBackend, clock: any MonotonicClock) {
        self.selected = preferred.selection
        self.clock = clock
    }

    func acquire(_ request: CapabilityRequest) async throws -> DeviceLease {
        let selection = try begin(request.context)
        defer { finish() }
        guard request.target == selection.session.scope.deviceID,
              request.key.backend == selection.revision,
              request.key.artifactDigest == selection.session.backendArtifact,
              request.key.route == selection.session.route else {
            throw MinimuxerFailure.make(.unavailable, request.context)
        }

        let owner = try await selection.readOwner(request.context, clock: clock)
        try checkOpen(request.context)
        guard owner.record.peer.protocolKind == request.key.protocolKind,
              let service = owner.serviceGeneration, service.serviceID == request.key.service else {
            throw MinimuxerFailure.make(.unavailable, request.context)
        }

        let capability = try await MinimuxerFailure.read(request.context) { try await selection.qualification(request) }
        try checkOpen(request.context)
        try await requireCurrent(owner, on: selection)
        try checkOpen(request.context)
        let now = clock.now()
        try capability.validate(
            for: request, currentScope: selection.session.scope,
            currentGenerations: selection.generations, at: now
        )
        guard capability.observedAt <= now else {
            throw MinimuxerFailure.make(.staleGeneration, request.context)
        }
        guard case .qualified = capability.status else {
            throw MinimuxerFailure.make(.unavailable, request.context)
        }

        let lease = try await MinimuxerFailure.read(request.context) { try await selection.servicePort.acquire(request) }
        guard leases[lease.id] == nil, checkingLeases.insert(lease.id).inserted else {
            throw MinimuxerFailure.make(.invariantViolation, request.context)
        }
        defer { checkingLeases.remove(lease.id) }
        do {
            try lease.validate(
                target: request.target, capability: request.capability, operation: request.context.operation,
                scope: selection.session.scope, generations: selection.generations, at: clock.now()
            )
            guard lease.serviceGeneration == service,
                  lease.expiresAt <= request.context.deadline.instant,
                  lease.expiresAt <= capability.expiresAt else {
                throw MinimuxerFailure.make(.staleGeneration, request.context)
            }
            try await requireCurrent(owner, on: selection)
            try checkOpen(request.context)
            leases[lease.id] = IssuedLease(value: lease, request: request, owner: owner)
            return lease
        } catch {
            await selection.servicePort.close(lease)
            throw error
        }
    }

    func observe(_ query: DeviceQuery, lease: DeviceLease) async throws -> DeviceObservation {
        let issued = try checkLease(lease)
        let selection = try begin(issued.request.context)
        defer { finish() }
        guard query.requiredCapability == lease.capability else {
            throw MinimuxerFailure.make(.invalidInput, issued.request.context)
        }
        switch query {
        case .installedApplications(let query):
            guard query.keys.allSatisfy({ $0.deviceID == lease.target }) else {
                throw MinimuxerFailure.make(.invalidInput, issued.request.context)
            }
        case .applicationContainerRead(let application, _):
            guard application.deviceID == lease.target else {
                throw MinimuxerFailure.make(.invalidInput, issued.request.context)
            }
        default:
            break
        }
        try await requireCurrent(issued.owner, on: selection)
        try checkOpen(issued.request.context)
        _ = try checkLease(lease)
        let observed = try await MinimuxerFailure.read(issued.request.context) {
            try await selection.servicePort.observe(query, lease: lease)
        }
        try await requireCurrent(issued.owner, on: selection)
        _ = try checkLease(lease)
        try observed.validate(
            for: query, lease: lease, currentScope: selection.session.scope,
            currentGenerations: selection.generations, at: clock.now()
        )
        return observed
    }

    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) async throws -> DeviceObservation {
        let issued = try checkLease(lease)
        let selection = try begin(issued.request.context)
        defer { finish() }
        try await requireCurrent(issued.owner, on: selection)
        try checkOpen(issued.request.context)
        _ = try checkLease(lease)
        try command.validate(
            lease: lease, effect: effect, currentScope: selection.session.scope,
            currentGenerations: selection.generations, at: clock.now()
        )

        let observed: DeviceObservation
        do {
            observed = try await selection.servicePort.perform(command, lease: lease, effect: effect)
        } catch let failure as Failure {
            guard failure.scope == lease.scope,
                  failure.operationID == lease.operation.operationID,
                  failure.attemptID == lease.operation.attemptID else {
                throw MinimuxerFailure.make(.unknownOutcome, issued.request.context, uncertain: true)
            }
            throw failure
        } catch {
            throw MinimuxerFailure.make(.unknownOutcome, issued.request.context, uncertain: true)
        }

        do {
            try observed.validate(for: effect, currentScope: selection.session.scope,
                                  currentGenerations: selection.generations)
            guard case .effect(let receipt) = observed.result,
                  receipt.serviceGeneration == lease.serviceGeneration else {
                throw MinimuxerFailure.make(.staleGeneration, issued.request.context)
            }
            if receipt.certainty == .partial || receipt.certainty == .unknown {
                return observed
            }
            try await requireCurrent(issued.owner, on: selection)
            _ = try checkLease(lease)
        } catch {
            throw MinimuxerFailure.make(.unknownOutcome, issued.request.context, uncertain: true)
        }
        return observed
    }

    func close(_ lease: DeviceLease) async {
        guard !draining, let selection = selected, leases[lease.id]?.value == lease else { return }
        leases.removeValue(forKey: lease.id)
        inFlight += 1
        defer { finish() }
        await selection.servicePort.close(lease)
    }

    /// A backend change on the same target uses the saved M02 revision and an exact
    /// qualified M10 capability. Recheck both before draining and at the cutover.
    func replaceBackend(
        from expected: NativeSessionBinding,
        to replacement: MinimuxerSelection,
        request: CapabilityRequest,
        saved: ConfigSnapshotID,
        policy: DrainPolicy,
        confirm: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard expected.scope == replacement.session.scope, replacement.session.scope == request.context.scope,
              replacement.session.configuration == saved, replacement.revision == request.key.backend,
              replacement.session.backendArtifact == request.key.artifactDigest,
              replacement.session.route == request.key.route else {
            throw MinimuxerFailure.make(.staleGeneration, request.context)
        }
        try await switchTarget(from: expected, to: replacement, context: request.context,
                               policy: policy, capability: request, confirm: confirm)
    }

    /// A target switch retains the admitted replacement and invalidates the old leases.
    func switchTarget(
        from expected: NativeSessionBinding,
        to replacement: MinimuxerSelection,
        context: DeviceRequestContext,
        policy: DrainPolicy
    ) async throws {
        try await switchTarget(from: expected, to: replacement, context: context,
                               policy: policy, capability: nil, confirm: nil)
    }

    private func switchTarget(
        from expected: NativeSessionBinding,
        to replacement: MinimuxerSelection,
        context: DeviceRequestContext,
        policy: DrainPolicy,
        capability: CapabilityRequest?,
        confirm: (@Sendable () async throws -> Void)?
    ) async throws {
        guard !draining, let previous = selected, previous.session == expected else {
            throw MinimuxerFailure.make(.staleGeneration, context)
        }
        guard expected.id != replacement.session.id,
              expected.scope.installationID == replacement.session.scope.installationID else {
            throw MinimuxerFailure.make(.invalidInput, context)
        }
        if expected.scope.deviceID == replacement.session.scope.deviceID,
           previous.revision != replacement.revision || expected.backendArtifact != replacement.session.backendArtifact,
           confirm == nil {
            throw MinimuxerFailure.make(.unavailable, context)
        }
        if policy == .requireExplicitReplan && (inFlight != 0 || !leases.isEmpty) {
            throw MinimuxerFailure.make(.userRejected, context)
        }

        draining = true
        defer { draining = false }
        let owner = try await replacement.readOwner(context, clock: clock)
        if let capability {
            guard owner.record.peer.protocolKind == capability.key.protocolKind,
                  owner.serviceGeneration?.serviceID == capability.key.service else {
                throw MinimuxerFailure.make(.unavailable, context)
            }
        }
        if policy != .cancelQueuedWork {
            await waitForInFlight()
            try await requireCurrent(owner, on: replacement)
        }
        try await confirm?()
        try context.validate(currentScope: replacement.session.scope, currentGenerations: replacement.generations,
                             at: clock.now())
        let cleanup = await previous.drain(policy)
        if policy == .cancelQueuedWork { await waitForInFlight() }

        // The previous native lifetime has ended. A failed cleanup or displaced
        // replacement must leave admission closed until M10 reconciles it.
        selected = nil
        leases.removeAll()
        if let failure = cleanup.failures.first {
            throw MinimuxerFailure.make(failure.code, context, phase: .cleaning, uncertain: confirm != nil)
        }
        do {
            try await requireCurrent(owner, on: replacement)
            try await confirm?()
            try context.validate(currentScope: replacement.session.scope, currentGenerations: replacement.generations,
                                 at: clock.now())
            selected = replacement
        } catch {
            guard confirm != nil else { throw error }
            throw MinimuxerFailure.make((error as? Failure)?.code ?? .unknownOutcome, context, uncertain: true)
        }
    }

    private func checkLease(_ lease: DeviceLease) throws -> IssuedLease {
        guard let issued = leases[lease.id], issued.value == lease else {
            throw MinimuxerFailure.make(.staleGeneration)
        }
        try lease.validate(
            target: issued.request.target, capability: issued.request.capability,
            operation: issued.request.context.operation, scope: issued.request.context.scope,
            generations: issued.request.context.generations, at: clock.now()
        )
        return issued
    }

    private func requireCurrent(_ owner: IDevicePairingSelection, on selection: MinimuxerSelection) async throws {
        guard try await selection.readOwner(owner.request, clock: clock) == owner else {
            throw MinimuxerFailure.make(.staleGeneration, owner.request)
        }
    }

    private func checkOpen(_ context: DeviceRequestContext) throws {
        guard !draining, selected != nil else { throw MinimuxerFailure.make(.unavailable, context) }
    }

    private func begin(_ context: DeviceRequestContext) throws -> MinimuxerSelection {
        try checkOpen(context)
        guard let selected else { throw MinimuxerFailure.make(.unavailable, context) }
        inFlight += 1
        return selected
    }

    private func finish() {
        inFlight -= 1
        if inFlight == 0 {
            let waiter = drainWaiter
            drainWaiter = nil
            waiter?.resume()
        }
    }

    private func waitForInFlight() async {
        if inFlight != 0 {
            await withCheckedContinuation { drainWaiter = $0 }
        }
    }
}

private enum MinimuxerFailure {
    static func read<Value: Sendable>(
        _ context: DeviceRequestContext, _ operation: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation()
        } catch {
            if let failure = error as? Failure {
                throw make(failure.code, context, phase: failure.phase)
            }
            throw make(error is CancellationError ? .cancelled : .backendFailure, context)
        }
    }

    static func make(
        _ code: FailureCode, _ context: DeviceRequestContext? = nil,
        phase: FailurePhase = .validating, uncertain: Bool = false
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .device, code: code, phase: uncertain && phase == .validating ? .observing : phase,
                retry: uncertain ? .afterReconciliation : .never,
                effectCertainty: uncertain ? .unknown : .unavailable,
                recoveryAction: uncertain ? .reconcileEffect : .none
            ),
            operationID: context?.operation.operationID,
            attemptID: context?.operation.attemptID,
            scope: context?.scope
        )
    }
}
