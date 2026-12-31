import ByStoreDomain

/// Coordinates one M03 credential attempt with the currently admitted M04 provider.
public actor AppleCredentialSignIn<Prepared: Sendable> {
    public enum Preparation: Sendable {
        case authenticated(Prepared)
        case interactionRequired(AccountChallengeProgress)
    }

    public enum Outcome: Sendable {
        case signedIn(AccountSnapshot)
        case interactionRequired(AccountChallengeProgress)
    }

    public typealias Current = @Sendable (LoginInput) async throws -> (AccountTeamScope, ProviderScope)
    public typealias Authenticate = @Sendable (LoginInput, AnisetteRequest, AnisetteLease) async throws -> Preparation
    public typealias Publish = @Sendable (LoginInput, Prepared) async throws -> AccountSnapshot
    public typealias Discard = @Sendable (Prepared) async -> Void

    private let acquire: @Sendable (AnisetteRequest) async throws -> AnisetteLease
    private let releaseHeaders: @Sendable (AnisetteLease) async throws -> Void
    private let clock: any MonotonicClock
    private let current: Current
    private let authenticate: Authenticate
    private let publish: Publish
    private let discard: Discard
    private var activeAccounts: Set<AccountID> = []

    /// Composition supplies the M03 authority, its proof adapter, and its sole account writer.
    /// Discard relinquishes only the ephemeral preparation. M17 owns staged token reconciliation.
    public init(anisette: any AnisettePort, clock: any MonotonicClock, current: @escaping Current,
                authenticate: @escaping Authenticate, publish: @escaping Publish, discard: @escaping Discard) {
        self.init(acquire: { try await anisette.acquire($0) }, release: { try await anisette.release($0) },
                  clock: clock, current: current, authenticate: authenticate, publish: publish, discard: discard)
    }

    /// Application composition can use the registered M04 preparation workflow directly.
    /// A credential attempt has no authority to configure, reset or transfer provider state.
    public init(anisette: AnisettePreparationWorkflow, clock: any MonotonicClock, current: @escaping Current,
                authenticate: @escaping Authenticate, publish: @escaping Publish, discard: @escaping Discard) {
        self.init(acquire: { try await anisette.acquire($0) }, release: { try await anisette.release($0) },
                  clock: clock, current: current, authenticate: authenticate, publish: publish, discard: discard)
    }

    private init(
        acquire: @escaping @Sendable (AnisetteRequest) async throws -> AnisetteLease,
        release: @escaping @Sendable (AnisetteLease) async throws -> Void,
        clock: any MonotonicClock, current: @escaping Current, authenticate: @escaping Authenticate,
        publish: @escaping Publish, discard: @escaping Discard
    ) {
        self.acquire = acquire
        self.releaseHeaders = release
        self.clock = clock
        self.current = current
        self.authenticate = authenticate
        self.publish = publish
        self.discard = discard
    }

    public func signIn(_ input: LoginInput) async throws -> Outcome {
        try check(input)
        try input.validate(at: clock.now())
        guard input.interactionPolicy == .foreground else { throw failure(.userRejected, input) }
        guard activeAccounts.insert(input.scope.accountID).inserted else { throw failure(.unavailable, input) }
        defer { activeAccounts.remove(input.scope.accountID) }

        let provider = try await currentProvider(for: input)
        let request = try AnisetteRequest(operation: input.operation, scope: provider,
            purpose: AnisettePurpose(rawValue: "apple-credential-sign-in"), deadline: input.deadline)
        let lease = try await read(input) { try await acquire(request) }
        guard lease.operation == request.operation, lease.scope == provider, lease.purpose == request.purpose,
              lease.deadline == request.deadline else {
            // A foreign lease is never ours to release.
            throw failure(.staleGeneration, input)
        }

        let preparation: Preparation
        do {
            try lease.validate(request: request, currentScope: try await currentProvider(for: input), at: clock.now())
            preparation = try await read(input) { try await authenticate(input, request, lease) }
        } catch {
            if let cleanup = await releaseFailure(lease, input: input) {
                let primary = (error as? Failure) ?? failure(.unavailable, input)
                throw ProviderCleanupRecoveryFailure(primaryFailure: primary, cleanupFailure: cleanup,
                    recoveryResourceID: lease.leaseID)
            }
            throw error
        }

        switch preparation {
        case .interactionRequired(let progress):
            try await release(lease, input: input)
            try await requireCurrent(provider, for: input)
            try validate(progress, for: input)
            return .interactionRequired(progress)
        case .authenticated(let candidate):
            do {
                try await release(lease, input: input)
                try await requireCurrent(provider, for: input)
                let snapshot = try await publish(input, candidate)
                await discard(candidate)
                // Cancellation after a confirmed owner write cannot undo its outcome.
                return .signedIn(snapshot)
            } catch {
                await discard(candidate)
                throw error
            }
        }
    }

    private func currentProvider(for input: LoginInput) async throws -> ProviderScope {
        try check(input)
        let (scope, provider) = try await read(input) { try await current(input) }
        try check(input)
        guard scope == input.scope, provider.installationID == scope.installationID,
              provider.owner == .loginAttempt(input.operation.attemptID),
              provider.providerID == input.providerPolicy.providerID,
              provider.revision.configurationRevision == input.providerPolicy.revision else {
            throw failure(.staleGeneration, input)
        }
        return provider
    }

    private func requireCurrent(_ provider: ProviderScope, for input: LoginInput) async throws {
        guard try await currentProvider(for: input) == provider else { throw failure(.staleGeneration, input) }
    }

    private func check(_ input: LoginInput) throws {
        if Task.isCancelled { throw failure(.cancelled, input) }
        if input.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, input) }
    }

    private func validate(_ update: AccountChallengeProgress, for input: LoginInput) throws {
        guard update.operation == input.operation, update.scope == input.scope else {
            throw failure(.staleGeneration, input)
        }
        let deadline: MonotonicDeadline
        switch update.progress {
        case .waiting(let challenge): deadline = challenge.deadline
        case .repairRequired(let repair): deadline = repair.deadline
        case .succeeded: throw failure(.integrityFailure, input)
        }
        guard deadline.instant <= input.deadline.instant else { throw failure(.invalidInput, input) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, input) }
    }

    private func release(_ lease: AnisetteLease, input: LoginInput) async throws {
        if let cleanup = await releaseFailure(lease, input: input) {
            throw ProviderCleanupRecoveryFailure(primaryFailure: cleanup, cleanupFailure: cleanup,
                recoveryResourceID: lease.leaseID)
        }
    }

    private func releaseFailure(_ lease: AnisetteLease, input: LoginInput) async -> Failure? {
        do {
            try await releaseHeaders(lease)
            return nil
        } catch let problem as Failure {
            return problem
        } catch {
            return Failure(classification: .init(domain: .authentication, code: .unknownOutcome, phase: .cleaning,
                retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
                operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope.scope)
        }
    }

    private func read<Value: Sendable>(_ input: LoginInput, _ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch let problem as ProviderAcquisitionRecoveryFailure {
            throw problem
        } catch let problem as ProviderCleanupRecoveryFailure {
            throw problem
        } catch let problem as Failure {
            throw problem
        } catch is CancellationError {
            throw failure(.cancelled, input)
        } catch {
            throw failure(.unavailable, input)
        }
    }

    private func failure(_ code: FailureCode, _ input: LoginInput) -> Failure {
        Failure(classification: .init(domain: .authentication, code: code, phase: .validating,
            retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .startNewAttempt), operationID: input.operation.operationID,
            attemptID: input.operation.attemptID, scope: input.scope.scope)
    }
}
