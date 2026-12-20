import Foundation
@_spi(PrivateStore) import ByStoreDomain

/// Evidence is created only after the injected Portal owner returns a validated page.
struct PortalAppIDObservation: Sendable {
    let query: PortalQuery
    let snapshot: PortalSnapshot
    let session: SessionLease
    fileprivate init(query: PortalQuery, snapshot: PortalSnapshot, session: SessionLease) {
        self.query = query
        self.snapshot = snapshot
        self.session = session
    }
}

struct PortalAppIDAuthorization: Sendable {
    let session: SessionLease
    fileprivate init(session: SessionLease) { self.session = session }
}

enum PortalAppIDTransition: Sendable {
    case observe(PortalAppIDObservation, expectedRecordRevision: UInt64?)
    case restore(PortalAppIDObservation, expectedRecordRevision: UInt64)
    case tombstone(expectedRecordRevision: UInt64, authorization: PortalAppIDAuthorization)
}

/// M05 owns the reconstructible P06 cache. Cached metadata never authorizes a remote effect.
public actor PortalRepository {
    private let store: PrivateStore
    private let schema: StoreSchema
    private let accounts: any AccountsPort
    private let portal: any PortalPort
    private let clock: any MonotonicClock

    public init(store: PrivateStore, schema: StoreSchema, accounts: any AccountsPort,
                portal: any PortalPort, clock: any MonotonicClock) {
        self.store = store
        self.schema = schema
        self.accounts = accounts
        self.portal = portal
        self.clock = clock
    }

    private func failure(_ code: FailureCode, scope: AccountTeamScope) -> Failure {
        Failure(classification: FailureClassification(domain: .persistence, code: code, phase: .validating,
            retry: code == .staleGeneration ? .newAttempt : .never, effectCertainty: .unavailable,
            recoveryAction: code == .staleGeneration ? .startNewAttempt : .none), scope: scope.scope)
    }

    private func authorize(_ scope: AccountTeamScope, deadline: MonotonicDeadline) async throws -> SessionLease {
        guard !Task.isCancelled else { throw failure(.cancelled, scope: scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: scope) }
        guard scope.teamID != nil else { throw failure(.invalidInput, scope: scope) }
        let lease = try await accounts.lease(scope, purpose: .portalRead)
        guard !Task.isCancelled else { throw failure(.cancelled, scope: scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: scope) }
        try lease.validate(scope: scope, purpose: .portalRead, at: clock.now())
        return lease
    }

    public func read(_ key: PortalResourceKey, scope: AccountTeamScope,
                     deadline: MonotonicDeadline) async throws -> PortalAppIDRecord? {
        _ = try await authorize(scope, deadline: deadline)
        try validate(key, scope: scope)
        let result = try await store.readHistorical(owner: .portal, key: .portalAppID(key),
            scope: scope.scope, generations: scope.generations)
        _ = try await authorize(scope, deadline: deadline)
        guard let result else { return nil }
        guard case .portalAppID(let record) = try result.valueForCurrentWork(), record.scope == scope,
              record.descriptor.key == key else { throw failure(.integrityFailure, scope: scope) }
        return record
    }

    /// The caller selects an exact resource and page. Only the current Portal read can supply
    /// the observation; a missing resource never implies deletion.
    public func refresh(_ key: PortalResourceKey, query: PortalQuery, expectedRecordRevision: UInt64?,
                 expectedStoreRevision: StoreRevision, operation: OperationIdentity) async throws -> CommitReceipt {
        try await observe(key, query: query, expectedRecordRevision: expectedRecordRevision,
            expectedStoreRevision: expectedStoreRevision, operation: operation, restore: false)
    }

    /// Reconstruction requires a fresh authoritative read and the exact tombstone revision.
    public func restore(_ key: PortalResourceKey, query: PortalQuery, expectedRecordRevision: UInt64,
                 expectedStoreRevision: StoreRevision, operation: OperationIdentity) async throws -> CommitReceipt {
        try await observe(key, query: query, expectedRecordRevision: expectedRecordRevision,
            expectedStoreRevision: expectedStoreRevision, operation: operation, restore: true)
    }

    private func observe(_ key: PortalResourceKey, query: PortalQuery, expectedRecordRevision: UInt64?,
                         expectedStoreRevision: StoreRevision, operation: OperationIdentity,
                         restore: Bool) async throws -> CommitReceipt {
        let scope = query.scope
        try validate(key, scope: scope)
        try expectedStoreRevision.validate(schema: schema, scope: scope.scope, generations: scope.generations)
        let session = try await authorize(scope, deadline: query.deadline)
        try query.validate(session: session, at: clock.now())
        let snapshot = try await portal.resources(query, session: session)
        let current = try await authorize(scope, deadline: query.deadline)
        guard current.reference == session.reference, current.credentialReference == session.credentialReference else {
            throw failure(.staleGeneration, scope: scope)
        }
        try snapshot.validate(query: query, session: current, at: clock.now())
        guard query.kind == .appID, let resource = snapshot.resources.first(where: { $0.key == key }),
              case .appID(let descriptor) = resource else { throw failure(.unavailable, scope: scope) }
        let record = try PortalAppIDRecord(scope: scope, descriptor: descriptor, observedAt: snapshot.fetchedAt, tombstoned: false)
        let observation = PortalAppIDObservation(query: query, snapshot: snapshot, session: current)
        let transition: PortalAppIDTransition
        if restore {
            guard let expectedRecordRevision else { throw failure(.invalidInput, scope: scope) }
            transition = .restore(observation, expectedRecordRevision: expectedRecordRevision)
        } else {
            transition = .observe(observation, expectedRecordRevision: expectedRecordRevision)
        }
        return try await commit(record, transition: transition, expected: expectedStoreRevision,
            operation: operation, deadline: query.deadline)
    }

    /// Local retirement retains private metadata and never issues a Portal delete.
    public func tombstone(_ key: PortalResourceKey, scope: AccountTeamScope, expectedRecordRevision: UInt64,
                   expectedStoreRevision: StoreRevision, operation: OperationIdentity,
                   deadline: MonotonicDeadline) async throws -> CommitReceipt {
        let session = try await authorize(scope, deadline: deadline)
        try validate(key, scope: scope)
        try expectedStoreRevision.validate(schema: schema, scope: scope.scope, generations: scope.generations)
        guard let current = try await store.readHistorical(owner: .portal, key: .portalAppID(key),
            scope: scope.scope, generations: scope.generations),
            current.recordRevision == expectedRecordRevision,
            case .portalAppID(let prior) = try current.valueForCurrentWork(), prior.scope == scope,
            !prior.tombstoned else { throw failure(.staleGeneration, scope: scope) }
        let record = try PortalAppIDRecord(scope: scope, descriptor: prior.descriptor,
                                           observedAt: prior.observedAt, tombstoned: true)
        return try await commit(record, transition: .tombstone(expectedRecordRevision: expectedRecordRevision,
            authorization: PortalAppIDAuthorization(session: session)),
            expected: expectedStoreRevision, operation: operation, deadline: deadline)
    }

    private func commit(_ record: PortalAppIDRecord, transition: PortalAppIDTransition, expected: StoreRevision,
                        operation: OperationIdentity, deadline: MonotonicDeadline) async throws -> CommitReceipt {
        let current = try await authorize(record.scope, deadline: deadline)
        switch transition {
        case .observe(let observation, _), .restore(let observation, _):
            guard current.reference == observation.session.reference,
                  current.credentialReference == observation.session.credentialReference else {
                throw failure(.staleGeneration, scope: record.scope)
            }
        case .tombstone(_, let authorization):
            guard current.reference == authorization.session.reference,
                  current.credentialReference == authorization.session.credentialReference else {
                throw failure(.staleGeneration, scope: record.scope)
            }
        }
        let plan = try OwnerMutationPlan(id: UUID(), owner: .portal, operation: operation,
            scope: record.scope.scope, generations: record.scope.generations, deadline: deadline,
            mutations: [.upsert(.portalAppID(record))])
        return try await store.commitPortalAppIDMutation(plan, transition: transition, expectedRevision: expected)
    }

    private func validate(_ key: PortalResourceKey, scope: AccountTeamScope) throws {
        guard key.kind == .appID, let team = scope.teamID,
              key.accountTeam == AccountTeamKey(accountID: scope.accountID, appleTeamID: team) else {
            throw failure(.userRejected, scope: scope)
        }
    }
}
