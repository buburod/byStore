import ByStoreDomain
import ByStoreAnisetteRemote
import Foundation

/// Native-free Infrastructure boundary for one explicitly approved operator. The injected
/// exchange uses the existing remote client and the owner's protected borrow authority.
public struct RemoteAnisetteAdapter: Sendable {
    public typealias Authorize = @Sendable (AnisetteRequest, ProviderConfiguration) async throws -> ContextGenerations
    public typealias ReadState = @Sendable (AnisetteRequest) async throws -> ProviderStateSnapshot?
    /// Reference-only state permits the selected client to borrow existing material through
    /// M17. Provisioning candidates are committed separately by M04 through its owner repository.
    public typealias Exchange = @Sendable (AnisetteRequest, ProviderConfiguration, ProviderStateSnapshot?) async throws -> AnisetteHeaders

    private let clock: any MonotonicClock
    private let authorize: Authorize
    private let readState: ReadState
    private let exchange: Exchange

    public init(clock: any MonotonicClock, authorize: @escaping Authorize,
                readState: @escaping ReadState, exchange: @escaping Exchange) {
        self.clock = clock
        self.authorize = authorize
        self.readState = readState
        self.exchange = exchange
    }

    /// Selects the native-free client for the exact M04 configuration and protected inputs.
    /// Query construction remains with the owner, which borrows retained state under M17.
    @_spi(RemoteAccountComposition)
    public struct ClientRegistration: Sendable {
        let authorize: Authorize
        let readState: ReadState
        let transport: any RemoteAnisetteTransport
        let currentConfiguration: @Sendable (AnisetteRequest) async throws -> ProviderConfiguration
        let query: @Sendable (AnisetteRequest, ProviderStateSnapshot?) async throws -> RemoteHeaderQuery

        public init(
            authorize: @escaping Authorize, readState: @escaping ReadState, transport: any RemoteAnisetteTransport,
            currentConfiguration: @escaping @Sendable (AnisetteRequest) async throws -> ProviderConfiguration,
            query: @escaping @Sendable (AnisetteRequest, ProviderStateSnapshot?) async throws -> RemoteHeaderQuery
        ) {
            self.authorize = authorize
            self.readState = readState
            self.transport = transport
            self.currentConfiguration = currentConfiguration
            self.query = query
        }
    }

    @_spi(RemoteAccountComposition)
    public init(clock: any MonotonicClock, registration: ClientRegistration) {
        let client = RemoteAnisetteClient(transport: registration.transport, clock: clock,
                                          currentConfiguration: registration.currentConfiguration)
        self.init(clock: clock, authorize: registration.authorize, readState: registration.readState) { request, configuration, state in
            let input = try await registration.query(request, state)
            switch (state, input) {
            case (nil, .legacy): break
            case (.some(let retained), .providerState(let scope, _, _)) where retained.scope == scope: break
            default: throw Self.failure(.staleGeneration, request)
            }
            return try await client.headers(for: request, using: configuration, query: input)
        }
    }

    init(clock: any MonotonicClock, repository: AnisetteRepository, authorize: @escaping Authorize,
         exchange: @escaping Exchange) {
        self.init(clock: clock, authorize: authorize, readState: { request in
            switch try await repository.read(request.scope, operation: request.operation, deadline: request.deadline) {
            case .absent: return nil
            case .retained(let state): return state
            case .conflicting: throw Self.failure(.conflictingIdentity, request)
            }
        }, exchange: exchange)
    }

    public func headers(for request: AnisetteRequest, using configuration: ProviderConfiguration,
                        expectedGenerations: ContextGenerations) async throws -> AnisetteHeaders {
        let generation = try await checkAuthority(request, configuration: configuration)
        guard generation == expectedGenerations else { throw Self.failure(.staleGeneration, request) }
        let state = try await readProtectedState(request)
        if let state {
            try state.validate(currentScope: request.scope)
            guard state.protectedGenerations == generation else { throw Self.failure(.staleGeneration, request) }
            switch state.provisioningStatus {
            case .unprovisioned, .ready: break
            case .provisioning, .quarantined: throw Self.failure(.unavailable, request)
            }
        }
        try await require(generation, request: request, configuration: configuration)
        let active = state?.provisioningStatus == .ready ? state : nil
        let result = try await readExchange(request, configuration: configuration, state: active)
        try await require(generation, request: request, configuration: configuration)
        guard try await readProtectedState(request) == state else { throw Self.failure(.staleGeneration, request) }
        try await require(generation, request: request, configuration: configuration)
        // The remote peer supplies only these two values. Device and account metadata
        // remain under the approved owner policy and are not accepted from the peer.
        guard result.entries.count == 2, result.value(for: .oneTimePassword) != nil,
              result.value(for: .machineID) != nil else { throw Self.failure(.invalidInput, request) }
        return result
    }

    private func readProtectedState(_ request: AnisetteRequest) async throws -> ProviderStateSnapshot? {
        do {
            return try await readState(request)
        } catch is CancellationError {
            throw Self.failure(.cancelled, request)
        } catch let problem as Failure {
            throw Self.bound(problem, request, replaceDomain: problem.domain == .transport ? .persistence : nil)
        } catch {
            // This boundary only reads committed metadata. It could not create a remote resource.
            throw Self.failure(.persistenceFailure, request, domain: .persistence)
        }
    }

    private func readExchange(_ request: AnisetteRequest, configuration: ProviderConfiguration,
                              state: ProviderStateSnapshot?) async throws -> AnisetteHeaders {
        do {
            return try await exchange(request, configuration, state)
        } catch let cleanup as ProviderCleanupRecoveryFailure {
            guard Self.belongs(cleanup.primaryFailure, to: request),
                  Self.belongs(cleanup.cleanupFailure, to: request) else { throw Self.unknown(request) }
            throw ProviderCleanupRecoveryFailure(primaryFailure: Self.bound(cleanup.primaryFailure, request),
                cleanupFailure: Self.bound(cleanup.cleanupFailure, request), recoveryResourceID: cleanup.recoveryResourceID)
        } catch let recovery as ProviderAcquisitionRecoveryFailure {
            guard recovery.operationID == request.operation.operationID,
                  recovery.attemptID == request.operation.attemptID,
                  Self.belongs(recovery.primaryFailure, to: request) else { throw Self.unknown(request) }
            throw ProviderAcquisitionRecoveryFailure(primaryFailure: Self.bound(recovery.primaryFailure, request),
                                                     operation: request.operation)
        } catch let problem as Failure {
            guard Self.belongs(problem, to: request) else { throw Self.unknown(request) }
            throw Self.bound(problem, request)
        } catch {
            throw Self.unknown(request)
        }
    }

    private func require(_ generations: ContextGenerations, request: AnisetteRequest,
                         configuration: ProviderConfiguration) async throws {
        guard try await checkAuthority(request, configuration: configuration) == generations else {
            throw Self.failure(.staleGeneration, request)
        }
    }

    private func checkAuthority(_ request: AnisetteRequest, configuration: ProviderConfiguration) async throws -> ContextGenerations {
        try check(request, configuration: configuration)
        let generation: ContextGenerations
        do {
            generation = try await authorize(request, configuration)
        } catch is CancellationError {
            throw Self.failure(.cancelled, request)
        } catch let problem as Failure {
            throw Self.bound(problem, request, replaceDomain: problem.domain == .transport ? .authentication : nil)
        } catch {
            throw Self.failure(.unavailable, request)
        }
        try check(request, configuration: configuration)
        return generation
    }

    private func check(_ request: AnisetteRequest, configuration: ProviderConfiguration) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, request) }
        let now = clock.now()
        try request.validate(currentScope: configuration.scope, at: now)
        try configuration.validate(currentScope: request.scope, at: now)
        guard configuration.mode == .remote else { throw Self.failure(.unavailable, request) }
    }

    private static func belongs(_ failure: Failure, to request: AnisetteRequest) -> Bool {
        (failure.operationID == nil || failure.operationID == request.operation.operationID)
            && (failure.attemptID == nil || failure.attemptID == request.operation.attemptID)
            && (failure.scope == nil || failure.scope == (try? request.scope.protectedStorageScope()))
    }

    private static func bound(_ failure: Failure, _ request: AnisetteRequest,
                              replaceDomain: FailureDomain? = nil) -> Failure {
        let c = failure.classification
        let classification = replaceDomain.map { domain in
            FailureClassification(domain: domain, code: c.code, phase: c.phase, retry: c.retry,
                                  effectCertainty: c.effectCertainty, recoveryAction: c.recoveryAction)
        } ?? c
        return Failure(classification: classification, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: try? request.scope.protectedStorageScope())
    }

    private static func unknown(_ request: AnisetteRequest) -> Failure {
        failure(.unknownOutcome, request, domain: .transport, certainty: .unknown)
    }

    private static func failure(_ code: FailureCode, _ request: AnisetteRequest,
                                domain: FailureDomain = .authentication, certainty: EffectCertainty = .unavailable) -> Failure {
        let unresolved = certainty == .unknown
        return Failure(classification: FailureClassification(domain: code == .cancelled ? .cancellation : domain,
            code: code, phase: .acquiring, retry: unresolved ? .afterReconciliation : .newAttempt,
            effectCertainty: certainty, recoveryAction: unresolved ? .reconcileEffect : .none),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID,
            scope: try? request.scope.protectedStorageScope())
    }
}
