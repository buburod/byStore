import SwiftUI
import ByStoreDomain
@_spi(PrivateStore) import ByStoreWorkflows
@_spi(PrivateStore) @_spi(PortalComposition) import ByStoreInfrastructure

/// Exact owner-facing services created for one selected logical scope.
/// The app root retains only the currently selected scope's read-only observer.
public struct AppScopedServices: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let operationObservation: any OperationObservationPort

    public init(scope: Scope, operationObservation: any OperationObservationPort) {
        self.scope = scope
        self.operationObservation = operationObservation
    }

    public var description: String { "AppScopedServices(<redacted>)" }
    public var debugDescription: String { description }
}

/// Builds owner services for the exact scope supplied by the application composition root.
/// Implementations retain or reuse owner actors only within their approved scope lifetime.
public protocol AppScopedServiceFactory: Sendable {
    func makeServices(for scope: Scope) async throws -> AppScopedServices
}

/// M17 storage and discovery mechanics plus the original business-owner participants.
/// A missing participant is explicitly reported as missing and leaves its registered partition
/// incomplete. Participant presence alone is not an inventory attestation or recovery approval.
public struct AppRecoveryPorts: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let persistence: any PersistenceResourceRecoveryPort
    public let journalDiscovery: any RecoveryJournalDiscoveryPort
    public let outboxDiscovery: any RecoveryOutboxDiscoveryPort
    private let ownerParticipants: [any ResourceOwnerRecoveryPort]

    public init(
        persistence: any PersistenceResourceRecoveryPort,
        journalDiscovery: any RecoveryJournalDiscoveryPort,
        outboxDiscovery: any RecoveryOutboxDiscoveryPort,
        ownerParticipants: [any ResourceOwnerRecoveryPort]
    ) throws {
        let owners = ownerParticipants.map(\.owner)
        guard Set(owners).count == owners.count else {
            throw AppCompositionFailure.invalidInput()
        }
        self.persistence = persistence
        self.journalDiscovery = journalDiscovery
        self.outboxDiscovery = outboxDiscovery
        self.ownerParticipants = ownerParticipants
    }

    public func participant(for partition: RecoveryPartition) -> RecoveryParticipantAvailability {
        guard let participant = ownerParticipants.first(where: { $0.owner == partition.owner }) else {
            return .missing(partition.owner)
        }
        return .registered(participant)
    }

    func preservationCoordinator(clock: any MonotonicClock) throws -> ResourceRecoveryCoordinator {
        try ResourceRecoveryCoordinator(
            persistence: persistence, owners: ownerParticipants,
            journal: journalDiscovery, outbox: outboxDiscovery, clock: clock
        )
    }

    public var description: String { "AppRecoveryPorts(<redacted>)" }
    public var debugDescription: String { description }
}

/// Availability only describes whether composition supplied an owner port. It never claims that
/// the owner returned a complete inventory, authorized an operation, or made a resource releasable.
public enum RecoveryParticipantAvailability: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case registered(any ResourceOwnerRecoveryPort)
    case missing(ProtectedValueOwner)

    public var description: String { "RecoveryParticipantAvailability(<redacted>)" }
    public var debugDescription: String { description }
}

/// Explicit headless behavior: a decision is unavailable unless a foreground broker is injected.
/// This adapter never manufactures an answer or interprets a missing UI as approval.
public struct UnavailableHeadlessDecisionPort: DecisionPort {
    public init() {}

    public func request(
        _ request: DecisionRequest,
        interaction: InteractionPolicy
    ) async throws -> DecisionAnswer {
        throw AppCompositionFailure.unavailableDecision()
    }
}

/// The sole app target boundary that maps platform scene values into the shared Domain contract.
public enum AppScenePhaseAdapter {
    public static func map(_ phase: ScenePhase) throws -> AppScenePhase {
        switch phase {
        case .active:
            .active
        case .inactive:
            .inactive
        case .background:
            .background
        @unknown default:
            throw AppCompositionFailure.unavailableScene()
        }
    }
}

private struct PendingServiceAssembly {
    let scope: Scope
    let scopeObservationID: ObservationID
    let attemptID: UUID
    let task: Task<AppScopedServices, any Error>
    var completionTask: Task<Void, Never>?
    var consumers: [UUID: CheckedContinuation<AppScopedServices, any Error>]
}

/// Resolves a single async read when either its task completes or its caller is cancelled.
/// The task remains independently owned; cancelling a presentation read never sends an owner
/// operation-cancel command.
private final class AsyncResultGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var result: Result<Value, any Error>?

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        lock.lock()
        guard let result else {
            self.continuation = continuation
            lock.unlock()
            return
        }
        lock.unlock()
        continuation.resume(with: result)
    }

    func resolve(_ result: Result<Value, any Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private func awaitTaskValue<Value: Sendable>(
    _ task: Task<Value, any Error>,
    onCancel: @escaping @Sendable () -> Void
) async throws -> Value {
    let gate = AsyncResultGate<Value>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            gate.install(continuation)
            Task {
                do {
                    gate.resolve(.success(try await task.value))
                } catch {
                    gate.resolve(.failure(error))
                }
            }
        }
    } onCancel: {
        onCancel()
        gate.resolve(.failure(CancellationError()))
    }
}

/// M01's constructor-injected composition root. It owns only selection and observation lifetime;
/// owner work continues under its own operation supervisor when the UI changes scope.
@MainActor
public final class AppComposition: CustomStringConvertible, CustomDebugStringConvertible {
    public let appShell: any AppShellPort
    public let decisionPort: any DecisionPort
    public let recoveryPorts: AppRecoveryPorts

    nonisolated static func portal(owner: AccountTeamScope, configuration: ConfigSnapshotID,
                                   binding: PrivateStore.ApplicationBinding, transport: ApplicationPortalTransport,
                                   revocations: (any IdentityCertificateRevocationPort)? = nil,
                                   clock: any MonotonicClock, validateSession: @escaping PortalSessionValidation) throws
        -> PortalComposition {
        guard owner.installationID == binding.installationID else {
            throw AppCompositionFailure.stale(scope: owner.scope)
        }
        return try PortalComposition(owner: owner, configuration: configuration,
            store: binding.store, schema: binding.schema, transport: transport, revocations: revocations,
            clock: clock, validateSession: validateSession)
    }

    nonisolated static func signingIdentities(for portal: PortalComposition, binding: PrivateStore.ApplicationBinding,
        vault: ScopedVault, files: ProtectedFileStore, profiles: ProvisioningRepository,
        registration: SigningIdentityOwnerRegistration, clock: any MonotonicClock,
        evaluator: any CertificateStatusEvaluationPort, requireAdmission: @escaping @Sendable () async throws -> Void
    ) throws -> SigningIdentityComposition {
        let identities = try registration.portal.authentication.signingIdentities(
            store: binding.store, schema: binding.schema, vault: vault, owner: portal.owner, transport: registration.portal.transport,
            decisions: registration.decisions, files: files, inputs: registration.inputs)
        var boundPortal = portal
        boundPortal.useScopedIdentityOwner(identities)
        return SigningIdentityComposition(portal: boundPortal, registration: registration, identities: identities,
            profiles: profiles, clock: clock, evaluator: evaluator, requireAdmission: requireAdmission)
    }

    private let scopedServiceFactory: any AppScopedServiceFactory
    private var activeScope: Scope?
    private var activeServices: AppScopedServices?
    private var pendingServices: PendingServiceAssembly?
    private var scopeObservationID = ObservationID(UUID())
    private var latestObservationRequestID: UUID?
    private var activeObservationID: ObservationID?
    private var activeEventCursor: EventSequence?
    private var scopeObservationTask: Task<Void, Never>?

    public init(
        appShell: any AppShellPort,
        decisionPort: any DecisionPort,
        scopedServiceFactory: any AppScopedServiceFactory,
        recoveryPorts: AppRecoveryPorts
    ) {
        self.appShell = appShell
        self.decisionPort = decisionPort
        self.scopedServiceFactory = scopedServiceFactory
        self.recoveryPorts = recoveryPorts
    }

    deinit {
        scopeObservationTask?.cancel()
        pendingServices?.task.cancel()
        pendingServices?.completionTask?.cancel()
    }

    /// Routes only the already-typed Domain value. URL parsing and owner authorization stay at
    /// their owning boundaries.
    public func route(
        _ input: UntrustedRoute,
        interaction: InteractionPolicy
    ) async throws -> RouteDecision {
        try await appShell.route(input, interaction: interaction)
    }

    /// Maps the platform scene value before delivering it through the shared app-shell port.
    public func transitionScene(to phase: ScenePhase) async throws {
        await appShell.transition(try AppScenePhaseAdapter.map(phase))
    }

    /// Returns the cached service assembly only while its exact scope remains selected.
    /// A scope switch cancels this composition's observer and discards only its scoped ports.
    public func services(for scope: Scope) async throws -> AppScopedServices {
        guard !Task.isCancelled else { throw AppCompositionFailure.cancelled(scope: scope) }
        let scopeID = select(scope)

        if let activeServices, activeServices.scope == scope {
            return activeServices
        }

        let attemptID: UUID
        if let pendingServices,
           pendingServices.scope == scope,
           pendingServices.scopeObservationID == scopeID {
            attemptID = pendingServices.attemptID
        } else {
            let factory = scopedServiceFactory
            let task = Task { try await factory.makeServices(for: scope) }
            attemptID = UUID()
            pendingServices = PendingServiceAssembly(
                scope: scope,
                scopeObservationID: scopeID,
                attemptID: attemptID,
                task: task,
                completionTask: nil,
                consumers: [:]
            )
            let completionTask = Task { [weak self] in
                let result: Result<AppScopedServices, any Error>
                do {
                    result = .success(try await awaitTaskValue(task, onCancel: { task.cancel() }))
                } catch {
                    result = .failure(error)
                }
                guard !Task.isCancelled else { return }
                self?.completeServiceAssembly(attemptID: attemptID, result: result)
            }
            pendingServices?.completionTask = completionTask
        }

        let consumerID = UUID()
        do {
            let services = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppScopedServices, any Error>) in
                    guard var pending = pendingServices,
                          pending.attemptID == attemptID,
                          pending.scopeObservationID == scopeID else {
                        continuation.resume(throwing: AppCompositionFailure.stale(scope: scope))
                        return
                    }
                    pending.consumers[consumerID] = continuation
                    pendingServices = pending
                }
            } onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.cancelServiceConsumer(consumerID, attemptID: attemptID)
                }
            }

            guard !Task.isCancelled else { throw AppCompositionFailure.cancelled(scope: scope) }
            guard activeScope == scope, scopeObservationID == scopeID else {
                throw AppCompositionFailure.stale(scope: scope)
            }
            return services
        } catch let failure as Failure {
            if Task.isCancelled { throw AppCompositionFailure.cancelled(scope: scope) }
            throw failure
        } catch {
            if Task.isCancelled { throw AppCompositionFailure.cancelled(scope: scope) }
            throw Failure.normalized(
                error,
                as: AppCompositionFailure.serviceFactoryFailure,
                scope: scope
            )
        }
    }

    /// Observes one operation through the selected scope's read-only port. Replacing the scope
    /// detaches this task without calling the owner's operation-cancel command.
    public func observe(
        _ operationID: OperationID,
        after cursor: EventSequence,
        onEvent: @escaping @MainActor @Sendable (CommittedOperationEvent) -> Void,
        onFailure: @escaping @MainActor @Sendable (Failure) -> Void
    ) async throws {
        guard !Task.isCancelled else { throw AppCompositionFailure.cancelled(scope: activeScope) }
        guard let scope = activeScope, let services = activeServices, services.scope == scope else {
            throw AppCompositionFailure.invalidInput(scope: activeScope)
        }
        let expectedScopeObservation = scopeObservationID
        let requestID = UUID()
        latestObservationRequestID = requestID

        let snapshot: OperationSnapshot
        do {
            let readTask = Task {
                try await services.operationObservation.snapshot(operationID)
            }
            snapshot = try await awaitTaskValue(readTask, onCancel: { readTask.cancel() })
        } catch {
            try validateObservation(
                scope: scope,
                expectedScopeID: expectedScopeObservation,
                requestID: requestID
            )
            if let failure = error as? Failure { throw failure }
            throw Failure.normalized(
                error,
                as: AppCompositionFailure.observationReadFailure,
                operationID: operationID,
                scope: scope
            )
        }
        try validateObservation(
            scope: scope,
            expectedScopeID: expectedScopeObservation,
            requestID: requestID
        )
        guard snapshot.operationID == operationID, snapshot.scope == scope else {
            throw AppCompositionFailure.stale(scope: scope, operationID: operationID)
        }
        guard cursor.rawValue <= snapshot.revision.rawValue else {
            throw AppCompositionFailure.stale(scope: scope, operationID: operationID)
        }
        let expectedGenerations = snapshot.generations

        let stream: AsyncThrowingStream<CommittedOperationEvent, Error>
        do {
            let readTask = Task {
                try await services.operationObservation.events(operationID, after: cursor)
            }
            stream = try await awaitTaskValue(readTask, onCancel: { readTask.cancel() })
        } catch {
            try validateObservation(
                scope: scope,
                expectedScopeID: expectedScopeObservation,
                requestID: requestID
            )
            if let failure = error as? Failure { throw failure }
            throw Failure.normalized(
                error,
                as: AppCompositionFailure.observationReadFailure,
                operationID: operationID,
                scope: scope
            )
        }
        try validateObservation(
            scope: scope,
            expectedScopeID: expectedScopeObservation,
            requestID: requestID
        )

        detachObservation()
        let observationID = ObservationID(UUID())
        activeObservationID = observationID
        activeEventCursor = cursor
        scopeObservationTask = Task { [weak self] in
            defer { self?.finishObservation(observationID) }
            do {
                for try await event in stream {
                    guard !Task.isCancelled, let self else { return }
                    guard self.deliver(
                        event,
                        operationID: operationID,
                        scope: scope,
                        expectedGenerations: expectedGenerations,
                        scopeObservationID: expectedScopeObservation,
                        observationID: observationID,
                        onEvent: onEvent,
                        onFailure: onFailure
                    ) else { return }
                }
            } catch let failure as Failure {
                guard !Task.isCancelled, let self else { return }
                self.deliver(
                    failure,
                    operationID: operationID,
                    scope: scope,
                    scopeObservationID: expectedScopeObservation,
                    observationID: observationID,
                    onFailure: onFailure
                )
            } catch {
                guard !Task.isCancelled, let self else { return }
                let failure = Failure.normalized(
                    error,
                    as: AppCompositionFailure.observationReadFailure,
                    operationID: operationID,
                    scope: scope
                )
                self.deliver(
                    failure,
                    operationID: operationID,
                    scope: scope,
                    scopeObservationID: expectedScopeObservation,
                    observationID: observationID,
                    onFailure: onFailure
                )
            }
        }
    }

    /// Explicitly detaches observation and releases this root's scoped service references.
    /// It never cancels or mutates the work owned by an operation service.
    public func clearScope() {
        guard activeScope != nil || activeServices != nil || pendingServices != nil || activeObservationID != nil else { return }
        activeScope = nil
        activeServices = nil
        cancelPendingServices()
        scopeObservationID = ObservationID(UUID())
        latestObservationRequestID = nil
        detachObservation()
    }

    private func select(_ scope: Scope) -> ObservationID {
        guard activeScope != scope else { return scopeObservationID }
        activeScope = scope
        activeServices = nil
        cancelPendingServices()
        scopeObservationID = ObservationID(UUID())
        latestObservationRequestID = nil
        detachObservation()
        return scopeObservationID
    }

    private func validateObservation(
        scope: Scope,
        expectedScopeID: ObservationID,
        requestID: UUID
    ) throws {
        guard !Task.isCancelled else { throw AppCompositionFailure.cancelled(scope: scope) }
        guard activeScope == scope,
              scopeObservationID == expectedScopeID,
              latestObservationRequestID == requestID else {
            throw AppCompositionFailure.stale(scope: scope)
        }
    }

    private func detachObservation() {
        scopeObservationTask?.cancel()
        scopeObservationTask = nil
        activeObservationID = nil
        activeEventCursor = nil
    }

    private func cancelPendingServices() {
        guard let pending = pendingServices else { return }
        pendingServices = nil
        pending.task.cancel()
        pending.completionTask?.cancel()
        let failure = AppCompositionFailure.stale(scope: pending.scope)
        for continuation in pending.consumers.values {
            continuation.resume(throwing: failure)
        }
    }

    private func cancelServiceConsumer(_ consumerID: UUID, attemptID: UUID) {
        guard var pending = pendingServices,
              pending.attemptID == attemptID,
              let continuation = pending.consumers.removeValue(forKey: consumerID) else { return }
        let scope = pending.scope
        if pending.consumers.isEmpty {
            pendingServices = nil
            pending.task.cancel()
            pending.completionTask?.cancel()
        } else {
            pendingServices = pending
        }
        continuation.resume(throwing: AppCompositionFailure.cancelled(scope: scope))
    }

    private func completeServiceAssembly(
        attemptID: UUID,
        result: Result<AppScopedServices, any Error>
    ) {
        guard let pending = pendingServices, pending.attemptID == attemptID else { return }
        pendingServices = nil

        let terminalResult: Result<AppScopedServices, Failure>
        guard activeScope == pending.scope,
              scopeObservationID == pending.scopeObservationID else {
            terminalResult = .failure(AppCompositionFailure.stale(scope: pending.scope))
            resumeConsumers(pending.consumers.values, with: terminalResult)
            return
        }

        switch result {
        case .success(let services) where services.scope == pending.scope:
            activeServices = services
            terminalResult = .success(services)
        case .success:
            terminalResult = .failure(AppCompositionFailure.invalidInput(scope: pending.scope))
        case .failure(let error):
            terminalResult = .failure(Failure.normalized(
                error,
                as: AppCompositionFailure.serviceFactoryFailure,
                scope: pending.scope
            ))
        }
        resumeConsumers(pending.consumers.values, with: terminalResult)
    }

    private func resumeConsumers(
        _ consumers: Dictionary<UUID, CheckedContinuation<AppScopedServices, any Error>>.Values,
        with result: Result<AppScopedServices, Failure>
    ) {
        for continuation in consumers {
            switch result {
            case .success(let services): continuation.resume(returning: services)
            case .failure(let failure): continuation.resume(throwing: failure)
            }
        }
    }

    private func deliver(
        _ event: CommittedOperationEvent,
        operationID: OperationID,
        scope: Scope,
        expectedGenerations: ContextGenerations,
        scopeObservationID: ObservationID,
        observationID: ObservationID,
        onEvent: @MainActor @Sendable (CommittedOperationEvent) -> Void,
        onFailure: @MainActor @Sendable (Failure) -> Void
    ) -> Bool {
        guard !Task.isCancelled,
              activeScope == scope,
              self.scopeObservationID == scopeObservationID,
              activeObservationID == observationID,
              event.operationID == operationID else { return false }
        guard event.generations == expectedGenerations,
              event.terminalSnapshot.map({
                  $0.operationID == operationID && $0.scope == scope && $0.generations == expectedGenerations
              }) ?? true else {
            onFailure(AppCompositionFailure.stale(scope: scope, operationID: operationID))
            return false
        }
        guard let cursor = activeEventCursor,
              event.event.expectedRevision == cursor,
              let next = try? cursor.successor(),
              event.committedRevision == next else {
            onFailure(AppCompositionFailure.stale(scope: scope, operationID: operationID))
            return false
        }
        activeEventCursor = event.committedRevision
        onEvent(event)
        return true
    }

    private func deliver(
        _ failure: Failure,
        operationID: OperationID,
        scope: Scope,
        scopeObservationID: ObservationID,
        observationID: ObservationID,
        onFailure: @MainActor @Sendable (Failure) -> Void
    ) {
        guard !Task.isCancelled,
              activeScope == scope,
              self.scopeObservationID == scopeObservationID,
              activeObservationID == observationID else { return }
        onFailure(failure)
    }

    private func finishObservation(_ observationID: ObservationID) {
        guard activeObservationID == observationID else { return }
        activeObservationID = nil
        activeEventCursor = nil
        scopeObservationTask = nil
    }

    nonisolated public var description: String { "AppComposition(<redacted>)" }
    nonisolated public var debugDescription: String { description }
}

private enum AppCompositionFailure {
    static let serviceFactoryFailure = FailureClassification(
        domain: .application,
        code: .backendFailure,
        phase: .acquiring,
        retry: .safeRead,
        effectCertainty: .unavailable,
        recoveryAction: .retrySafeRead
    )

    static let observationReadFailure = FailureClassification(
        domain: .application,
        code: .backendFailure,
        phase: .observing,
        retry: .safeRead,
        effectCertainty: .unavailable,
        recoveryAction: .retrySafeRead
    )

    static func invalidInput(scope: Scope? = nil) -> Failure {
        make(.invalidInput, domain: .application, phase: .validating, scope: scope)
    }

    static func stale(scope: Scope? = nil, operationID: OperationID? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            phase: .observing,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .startNewAttempt,
            operationID: operationID,
            scope: scope
        )
    }

    static func cancelled(scope: Scope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            phase: .observing,
            retry: .newAttempt,
            effectCertainty: .cancelled,
            recoveryAction: .startNewAttempt,
            scope: scope
        )
    }

    static func unavailableDecision() -> Failure {
        make(
            .unavailable,
            domain: .userInteraction,
            phase: .awaitingDecision,
            retry: .userAction,
            effectCertainty: .unavailable,
            recoveryAction: .chooseSupportedCapability
        )
    }

    static func unavailableScene() -> Failure {
        make(
            .unavailable,
            domain: .application,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        )
    }

    private static func make(
        _ code: FailureCode,
        domain: FailureDomain,
        phase: FailurePhase,
        retry: RetryDisposition = .never,
        effectCertainty: EffectCertainty = .unavailable,
        recoveryAction: RecoveryAction = .none,
        operationID: OperationID? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: effectCertainty,
                recoveryAction: recoveryAction
            ),
            operationID: operationID,
            scope: scope
        )
    }
}


extension RecoveryStartupComposition {
    /// Assemble the catalog over the startup-owned storage root. Source requests are initiated
    /// by the owner workflows after an explicit preview or refresh action.
    func catalogForPresentation(operatingSystem: CatalogOSVersion) async throws -> CatalogComposition {
        let owners = try await artifactOwners()
        let settings = try await settingsConfiguration()
        let snapshot = try await settings.configuration.snapshot(settings.scope)
        try Task.checkCancellation()
        let context = try CatalogBrowseContext(scope: settings.scope.identity, generations: .init(),
            configuration: snapshot.id, registryGeneration: .init(rawValue: 1), operatingSystem: operatingSystem,
            platform: ReleasePlatformID("ios"))
        let clock = ProtectedFileSystemClock()
        let feed = CatalogFeedHTTPReader(clock: clock)
        return try CatalogComposition(context: context, clock: clock, configuration: settings.configuration,
            repository: owners.catalog, sourceConfiguration: { try await catalogSourceOverrides($0, context: $1) },
            fetchPreview: { input, policy in
                let received = try await feed.read(input.url, policy: policy)
                guard let body = received.body else { throw composedCatalogFailure(.transportFailure, input.context) }
                return SourceFeedResponse(data: body, finalURL: received.finalURL, redirects: received.redirects,
                                          validators: received.validators)
            },
            fetchRefresh: { input in
                let received = try await feed.read(input.input.url, policy: input.policy, admittedFinal: input.approvedFinalIdentity,
                                                   validators: input.validators)
                guard let body = received.body else { return .notModified(finalURL: received.finalURL) }
                return .feed(SourceFeedResponse(data: body, finalURL: received.finalURL, redirects: received.redirects,
                                                validators: received.validators))
            })
    }
}

extension RecoveryStartupComposition {
    /// Compose the existing M08 operation over the same files and repository used by recovery.
    func artifactIngressForPresentation(operatingSystem: CatalogOSVersion) async throws -> ArtifactIngressComposition {
        let owners = try await artifactOwners()
        let settings = try await settingsConfiguration()
        let clock = ProtectedFileSystemClock()
        let spool = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let archives = ConfinedArchiveAdapter(files: owners.files, stageParent: spool, clock: clock)
        let inspection = BundleManifestInspector(files: owners.files, archives: archives, clock: clock)
        return ArtifactIngressComposition(installation: settings.scope.identity.installationID,
            operatingSystem: operatingSystem, platform: .init("ios"), settings: settings.configuration, clock: clock,
            originals: owners.artifacts, capture: { intent, document, validate in
                let input = intent.acquisition
                let downloader = ArtifactDownloader(repository: owners.artifacts, files: owners.files, sources: owners.sources,
                    archives: archives, rootID: owners.rootID, stageParent: spool, clock: clock) { id, operation, scope, generations in
                        guard let document, input.source == .localSelection(id), input.operation == operation,
                              input.scope == scope, input.generations == generations else {
                            throw composedCatalogFailure(.staleGeneration)
                        }
                        return document
                    }
                let workflow = IpaAndAppDirectoryAcquisition(clock: clock, current: { operation in
                    guard operation == input.operation else { throw composedCatalogFailure(.staleGeneration) }
                    try await validate()
                    return (input.scope, input.generations)
                }, capture: { try await downloader.capture($0, policy: $1, archive: $2, expected: $3, revalidate: $4) })
                let revision = try await owners.artifacts.acquisitionRevision(for: input)
                return try await workflow.acquire(input, policy: intent.acquisitionPolicy, archive: intent.archivePolicy,
                                                  expected: revision)
            }, inspect: { original, policy in
                let observed = try await inspection.inspectForReview(original, policy: policy)
                let targets = try observed.permissions.map {
                    try PermissionReview.TargetPermissions(path: $0.path, entitlements: $0.entitlements, privacyKeys: $0.usageKeys)
                }
                return try PermissionReview.Inspection(metadata: observed.metadata, lease: original.lease, targets: targets)
            })
    }
}

extension RecoveryStartupComposition {
    func providerSettingsForPresentation(decisions: any DecisionPort) async throws
        -> ProviderSettingsPresentationDependencies {
        let owners = try await providerRegistryOwners()
        let installation = owners.scope.identity.installationID
        let repository = owners.configuration
        let service = try ConfigurationService(repository: repository, schema: owners.schema, ownerPorts: [])
        let provider = try await remoteProviderForPresentation()
        let preparation: AnisettePreparationWorkflow?
        if let provider {
            guard provider.scope.installationID == installation else { throw registryCompositionFailure(.staleGeneration) }
            preparation = try await owners.registry.prepareProvider(
                owner: provider.scope.owner, decisions: decisions,
                runtime: RemoteAccountProvider(registration: provider, clock: owners.clock))
        } else {
            preparation = nil
        }
        return ProviderSettingsPresentationDependencies(configuration: service, preparation: preparation,
            decisions: decisions, registryInstallation: installation, providerScope: provider?.scope,
            registryTransfer: owners.registry,
            contextForSnapshot: { scope, expected in
                let saved = try await repository.snapshot(scope)
                guard saved.id == expected else { throw registryCompositionFailure(.staleGeneration) }
                let generations: ContextGenerations
                if scope == owners.scope {
                    generations = .init()
                } else {
                    guard let provider, let preparation, scope.kind == .accountProvider,
                          try provider.scope.protectedStorageScope() == scope.identity,
                          let status = try await preparation.activeProviderStatus(for: provider.scope) else {
                        throw registryCompositionFailure(.unavailable)
                    }
                    generations = status.generations
                }
                try Task.checkCancellation()
                return try FrozenContext(operationID: .init(UUID()), scope: scope.identity,
                    configurationRevision: saved.revision, generations: generations,
                    deadline: OperationDeadline(instant: Date().addingTimeInterval(120)),
                    interactionPolicy: .foreground)
            }, clock: owners.clock)
    }
}
