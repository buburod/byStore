import ByStoreDomain

/// Applies a saved M02 preference through the M10 session owner. Each operation still
/// needs its own qualified capability and lease after the backend changes.
public actor BackendSelection {
    public enum Activation: Sendable {
        case startup
        case hotSwap(DrainPolicy)
    }

    public enum Outcome: Equatable, Sendable {
        case selected(ConfigSnapshotID, DeviceBackendRevision)
        case savedForNextStart(ConfigSnapshotID)
    }

    public typealias ReadQualification = @Sendable (CapabilityRequest) async throws -> CapabilitySnapshot
    public typealias Confirm = @Sendable () async throws -> Void

    /// M10 binds the exact session, configuration, artifact and generations before using this
    /// request. Startup requires an empty lane. Hot swap requires the expected prior session
    /// and a completed drain. Call confirm before those changes and again at publication.
    /// Return only after publishing the selected session in the owner lane.
    public typealias Activate = @Sendable (
        CapabilityRequest, ConfigSnapshotID, Activation, @escaping Confirm
    ) async throws -> Void

    private let configuration: any ConfigurationPort
    private let clock: any MonotonicClock
    private let readQualification: ReadQualification
    private let activate: Activate
    private var selecting = false

    public init(configuration: any ConfigurationPort, clock: any MonotonicClock,
                readQualification: @escaping ReadQualification, activate: @escaping Activate) {
        self.configuration = configuration
        self.clock = clock
        self.readQualification = readQualification
        self.activate = activate
    }

    public func select(_ request: CapabilityRequest, saved: ConfigSnapshotID, activation: Activation) async throws -> Outcome {
        let context = request.context
        try check(context)
        let identity = try Scope(installationID: context.scope.installationID, deviceID: request.target)
        guard saved.scope == identity, context.generations.pairing != nil else {
            throw Self.failure(.staleGeneration, context)
        }
        guard !selecting else { throw Self.failure(.unavailable, context) }
        selecting = true
        defer { selecting = false }

        let scope = try SettingScope(identity: identity)
        let settings = try await readSettings(scope, saved: saved, context: context)
        guard settings.gatewayBackendPreference.rawValue == request.key.backend.identifier else {
            throw Self.failure(.invalidInput, context)
        }
        if case .hotSwap = activation, !settings.isBackendHotswapPreferred {
            return .savedForNextStart(saved)
        }

        let confirm: Confirm = { [self] in
            let evidence: CapabilitySnapshot
            do {
                evidence = try await readQualification(request)
            } catch {
                throw Self.bound(error, to: context, defaultCode: .unavailable)
            }
            _ = try await readSettings(scope, saved: saved, context: context)
            let now = clock.now()
            try evidence.validate(for: request, currentScope: context.scope,
                                  currentGenerations: context.generations, at: now)
            guard evidence.observedAt <= now else { throw Self.failure(.staleGeneration, context) }
            guard case .qualified = evidence.status else { throw Self.failure(.unavailable, context) }
        }
        try await confirm()
        do {
            try await activate(request, saved, activation, confirm)
        } catch {
            throw Self.bound(error, to: context, defaultCode: .unknownOutcome)
        }
        return .selected(saved, request.key.backend)
    }

    private func readSettings(_ scope: SettingScope, saved: ConfigSnapshotID,
                              context: DeviceRequestContext) async throws -> M10DeviceConnectivityConfiguration {
        try check(context)
        let snapshot: ConfigSnapshot
        do {
            snapshot = try await configuration.snapshot(scope)
        } catch {
            throw Self.bound(error, to: context, defaultCode: .unavailable)
        }
        try check(context)
        guard snapshot.id == saved else { throw Self.failure(.staleGeneration, context) }
        return try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: scope,
                                                       expectedRevision: saved.revision)
    }

    private func check(_ context: DeviceRequestContext) throws {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
    }

    private static func bound(_ error: Error, to context: DeviceRequestContext, defaultCode: FailureCode) -> Failure {
        if let failure = error as? Failure {
            return Failure(classification: failure.classification, operationID: context.operation.operationID,
                           attemptID: context.operation.attemptID, scope: context.scope)
        }
        let cancelledBeforeDispatch = error is CancellationError && defaultCode != .unknownOutcome
        return Self.failure(cancelledBeforeDispatch ? .cancelled : defaultCode, context)
    }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .device, code: code,
            phase: uncertain ? .observing : .validating, retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
