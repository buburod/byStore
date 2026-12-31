import ByStoreDomain
import Foundation

/// Revalidates one stored M03 session with a fresh, scoped provider exchange.
public actor SessionRestoreAndExpiry {
    public struct Request: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let scope: AccountTeamScope
        public let session: SessionReference
        public let purpose: ApplePurpose
        public let interaction: InteractionPolicy
        public let deadline: MonotonicDeadline

        public init(operation: OperationIdentity, scope: AccountTeamScope, session: SessionReference,
                    purpose: ApplePurpose, interaction: InteractionPolicy, deadline: MonotonicDeadline) {
            self.operation = operation
            self.scope = scope
            self.session = session
            self.purpose = purpose
            self.interaction = interaction
            self.deadline = deadline
        }

        public var description: String { "SessionRestoreAndExpiry.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The current M03 writer snapshot. The credential reference is only an opaque M17 key.
    public struct Stored: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let record: AuthenticationSessionRecord
        public let revision: StoreRevision
        public let selectionRevision: UInt64

        public init(record: AuthenticationSessionRecord, revision: StoreRevision, selectionRevision: UInt64) {
            self.record = record
            self.revision = revision
            self.selectionRevision = selectionRevision
        }

        public var description: String { "SessionRestoreAndExpiry.Stored(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum State: Equatable, Sendable {
        case stored(Stored)
        case status(SessionStatus)
    }

    public struct Observation: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Result: Equatable, Sendable {
            case accepted(AppleAccountIdentityClaim)
            case rejected
        }

        public let operation: OperationIdentity
        public let session: SessionReference
        public let scope: AccountTeamScope
        public let provider: ProviderScope
        public let leaseID: UUID
        public let result: Result

        public init(operation: OperationIdentity, session: SessionReference, scope: AccountTeamScope,
                    provider: ProviderScope, leaseID: UUID, result: Result) {
            self.operation = operation
            self.session = session
            self.scope = scope
            self.provider = provider
            self.leaseID = leaseID
            self.result = result
        }

        public var description: String { "SessionRestoreAndExpiry.Observation(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Reason: Equatable, Sendable { case expired, invalidated, rejected }
    public enum Outcome: Equatable, Sendable {
        case accepted(SessionLease)
        case reauthenticationRequired(Reason)
        case deferred(Reason)
        case locked
    }

    public typealias Read = @Sendable (Request) async throws -> State
    public typealias CurrentProvider = @Sendable (Request) async throws -> ProviderScope
    public typealias Probe = @Sendable (Request, Stored, AnisetteLease) async throws -> Observation
    public typealias Adopt = @Sendable (Request, Stored, Observation) async throws -> SessionLease
    public typealias Invalidate = @Sendable (Request, Stored, Observation) async throws -> Void

    private let acquire: @Sendable (AnisetteRequest) async throws -> AnisetteLease
    private let releaseHeaders: @Sendable (AnisetteLease) async throws -> Void
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let read: Read
    private let currentProvider: CurrentProvider
    private let probe: Probe
    private let adopt: Adopt
    private let invalidate: Invalidate
    private var active: Set<AccountID> = []

    /// Probe is a harmless Apple read. Adopt and invalidate must use M03's existing
    /// authoritative writer and reconcile the exact attempt if its result is uncertain.
    public init(anisette: any AnisettePort, clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
                read: @escaping Read, currentProvider: @escaping CurrentProvider, probe: @escaping Probe,
                adopt: @escaping Adopt, invalidate: @escaping Invalidate) {
        self.init(acquire: { try await anisette.acquire($0) }, release: { try await anisette.release($0) },
                  clock: clock, wallTime: wallTime, read: read, currentProvider: currentProvider,
                  probe: probe, adopt: adopt, invalidate: invalidate)
    }

    public init(anisette: AnisettePreparationWorkflow, clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
                read: @escaping Read, currentProvider: @escaping CurrentProvider, probe: @escaping Probe,
                adopt: @escaping Adopt, invalidate: @escaping Invalidate) {
        self.init(acquire: { try await anisette.acquire($0) }, release: { try await anisette.release($0) },
                  clock: clock, wallTime: wallTime, read: read, currentProvider: currentProvider,
                  probe: probe, adopt: adopt, invalidate: invalidate)
    }

    private init(
        acquire: @escaping @Sendable (AnisetteRequest) async throws -> AnisetteLease,
        release: @escaping @Sendable (AnisetteLease) async throws -> Void,
        clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date, read: @escaping Read,
        currentProvider: @escaping CurrentProvider, probe: @escaping Probe, adopt: @escaping Adopt,
        invalidate: @escaping Invalidate
    ) {
        self.acquire = acquire
        self.releaseHeaders = release
        self.clock = clock
        self.wallTime = wallTime
        self.read = read
        self.currentProvider = currentProvider
        self.probe = probe
        self.adopt = adopt
        self.invalidate = invalidate
    }

    public func restore(_ request: Request) async throws -> Outcome {
        do {
            return try await performRestore(request)
        } catch let problem as Failure {
            throw problem
        } catch let problem as ProviderCleanupRecoveryFailure {
            throw problem
        } catch let problem as ProviderAcquisitionRecoveryFailure {
            throw problem
        } catch is CancellationError {
            throw failure(.cancelled, request)
        } catch {
            throw failure(.unavailable, request)
        }
    }

    private func performRestore(_ request: Request) async throws -> Outcome {
        try check(request)
        guard request.session.accountID == request.scope.accountID,
              request.session.accountGeneration == request.scope.generations.account,
              request.session.sessionGeneration == request.scope.generations.session else {
            throw failure(.staleGeneration, request)
        }
        guard active.insert(request.scope.accountID).inserted else { throw failure(.unavailable, request) }
        defer { active.remove(request.scope.accountID) }
        let state = try await read(request)
        try check(request)
        guard case .stored(let stored) = state else {
            guard case .status(let status) = state else { throw failure(.integrityFailure, request) }
            return try disposition(status, request: request)
        }
        guard stored.record.reference == request.session, stored.revision.scope == request.scope.scope,
              stored.revision.generations == request.scope.generations, stored.selectionRevision > 0 else {
            throw failure(.staleGeneration, request)
        }
        try stored.record.credentialReference.validate(owner: .accounts, purpose: .accountCredential,
            scope: Scope(installationID: request.scope.installationID, accountID: request.scope.accountID),
            generations: ContextGenerations(account: request.session.accountGeneration, session: request.session.sessionGeneration),
            protectionClass: .accountCredential)
        if expired(stored.record) { return disposition(.expired, request: request) }

        let provider = try await currentProvider(request)
        try check(request)
        guard provider.installationID == request.scope.installationID, provider.owner == .account(request.scope.accountID),
              provider.providerID == request.session.providerPolicy.providerID,
              provider.revision.configurationRevision == request.session.providerPolicy.revision else {
            throw failure(.staleGeneration, request)
        }
        let exchange = try AnisetteRequest(operation: request.operation, scope: provider,
            purpose: AnisettePurpose(rawValue: "apple-session-verification"), deadline: request.deadline)
        let observation = try await observe(request, stored: stored, exchange: exchange)
        try check(request)
        guard try await read(request) == state, try await currentProvider(request) == provider else {
            throw failure(.staleGeneration, request)
        }
        try check(request)
        switch observation.result {
        case .accepted(let identity):
            guard identity == stored.record.verifiedIdentity.claim else { throw failure(.userRejected, request) }
            if expired(stored.record) { return disposition(.expired, request: request) }
            let lease: SessionLease
            do {
                lease = try await adopt(request, stored, observation)
            } catch let problem as Failure {
                throw problem
            } catch {
                throw failure(.unknownOutcome, request, phase: .committing)
            }
            try validate(lease, request: request)
            guard lease.credentialReference == stored.record.credentialReference else {
                throw failure(.integrityFailure, request)
            }
            return .accepted(lease)
        case .rejected:
            do {
                try await invalidate(request, stored, observation)
            } catch let problem as Failure {
                throw problem
            } catch {
                throw failure(.unknownOutcome, request, phase: .committing)
            }
            return disposition(.rejected, request: request)
        }
    }

    private func observe(_ request: Request, stored: Stored, exchange: AnisetteRequest) async throws -> Observation {
        let lease = try await acquire(exchange)
        guard lease.scope == exchange.scope, lease.operation == exchange.operation, lease.purpose == exchange.purpose,
              lease.deadline == exchange.deadline else { throw failure(.staleGeneration, request) }
        let observed: Observation
        do {
            try check(request)
            guard try await read(request) == .stored(stored) else { throw failure(.staleGeneration, request) }
            try check(request)
            try lease.validate(request: exchange, currentScope: try await currentProvider(request), at: clock.now())
            try check(request)
            observed = try await probe(request, stored, lease)
            try check(request)
            guard observed.operation == request.operation, observed.session == request.session,
                  observed.scope == request.scope, observed.provider == exchange.scope, observed.leaseID == lease.leaseID else {
                throw failure(.staleGeneration, request)
            }
        } catch {
            if let cleanup = await release(lease, request: request) {
                let primary = error as? Failure ?? failure(error is CancellationError ? .cancelled : .unavailable, request)
                throw ProviderCleanupRecoveryFailure(primaryFailure: primary, cleanupFailure: cleanup,
                    recoveryResourceID: lease.leaseID)
            }
            throw error
        }
        if let cleanup = await release(lease, request: request) {
            throw ProviderCleanupRecoveryFailure(primaryFailure: cleanup, cleanupFailure: cleanup,
                recoveryResourceID: lease.leaseID)
        }
        return observed
    }

    private func release(_ lease: AnisetteLease, request: Request) async -> Failure? {
        do {
            try await releaseHeaders(lease)
            return nil
        } catch {
            return error as? Failure ?? failure(.unknownOutcome, request, phase: .cleaning)
        }
    }

    private func disposition(_ status: SessionStatus, request: Request) throws -> Outcome {
        switch status {
        case .liveAccepted(let lease):
            try validate(lease, request: request)
            return .accepted(lease)
        case .expired(let reference) where reference == request.session: return disposition(.expired, request: request)
        case .invalidated(let reference) where reference == request.session: return disposition(.invalidated, request: request)
        case .locked(let reference) where reference == request.session: return .locked
        default: throw failure(.staleGeneration, request)
        }
    }

    private func disposition(_ reason: Reason, request: Request) -> Outcome {
        request.interaction == .foreground ? .reauthenticationRequired(reason) : .deferred(reason)
    }

    private func validate(_ lease: SessionLease, request: Request) throws {
        guard lease.reference == request.session else { throw failure(.staleGeneration, request) }
        try lease.validate(scope: request.scope, purpose: request.purpose, at: clock.now())
    }

    private func expired(_ record: AuthenticationSessionRecord) -> Bool {
        guard case .known(let expiry) = record.expiryEvidence else { return false }
        return expiry <= wallTime()
    }

    private func check(_ request: Request) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        if request.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, request) }
    }

    private func failure(_ code: FailureCode, _ request: Request, phase: FailurePhase = .validating) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: .authentication, code: code,
            phase: phase, retry: uncertain ? .afterReconciliation : .newAttempt,
            effectCertainty: uncertain ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .startNewAttempt),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.scope.scope)
    }
}
