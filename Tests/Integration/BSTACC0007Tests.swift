import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTACC0007Tests: XCTestCase {
    func testReopenedTokenRequiresFreshScopedAcceptanceBeforeIssuingALease() async throws {
        try await withFixture { fixture in
            let initial = try await fixture.owner.restore(fixture.request.session, scope: fixture.request.scope)
            XCTAssertEqual(initial, .storedUnverified(fixture.request.session))
            await expect(.unavailable, fixture) {
                _ = try await fixture.owner.lease(fixture.request.scope, purpose: fixture.request.purpose)
            }
            guard case .accepted(let lease) = try await fixture.restore() else { return XCTFail("Expected verified reentry.") }
            XCTAssertEqual(lease.reference, fixture.request.session)
            XCTAssertEqual(lease.credentialReference, fixture.record.credentialReference)
            XCTAssertEqual(lease.scope, fixture.request.scope)
            XCTAssertEqual(lease.purpose, .portalRead)
            let events = await fixture.peer.events
            XCTAssertEqual(events, ["acquire", "probe", "release"])
            let persisted = try await fixture.store.readHistorical(owner: .accounts, key: .session(lease.reference.sessionID),
                scope: fixture.request.scope.scope, generations: fixture.request.scope.generations)
            guard case .session(let record)? = persisted?.historicalRecord else {
                return XCTFail("Expected an authoritative session record.")
            }
            XCTAssertEqual(record.lastAcceptedAt, RestoreFixture.now)
            XCTAssertEqual(record.expiryEvidence, .unknown)
            XCTAssertFalse(String(reflecting: lease).contains("private-restore"))

            try await fixture.store.close()
            let reopened = fixture.makeStore()
            _ = try await reopened.open(fixture.schema)
            let reopenedOwner = AccountsRepository(store: reopened, schema: fixture.schema, clock: fixture.clock)
            let afterRestart = try await reopenedOwner.restore(lease.reference, scope: lease.scope)
            XCTAssertEqual(afterRestart, .storedUnverified(lease.reference))
            try await reopened.close()
        }
    }

    func testFirstRejectionAdvancesOnlyTheSessionGenerationAndDefersHeadlessLogin() async throws {
        try await withFixture(mode: .revoked, interaction: .backgroundReadOnly) { fixture in
            let result = try await fixture.restore()
            XCTAssertEqual(result, .deferred(.rejected))
            let status = try await fixture.owner.restore(fixture.request.session, scope: fixture.request.scope)
            XCTAssertEqual(status, .invalidated(fixture.request.session))
            let readback = try await fixture.owner.reconcile(fixture.request.operation)
            XCTAssertEqual(readback.intent.proposed.scope, fixture.request.scope.scope)
            XCTAssertEqual(readback.intent.proposed.generations.account, fixture.request.scope.generations.account)
            XCTAssertEqual(readback.intent.proposed.generations.session?.rawValue,
                           fixture.request.session.sessionGeneration.rawValue + 1)
            XCTAssertNotNil(readback.ownerCommit)
            let original = try await fixture.store.readHistorical(owner: .accounts,
                key: .session(fixture.request.session.sessionID), scope: fixture.request.scope.scope,
                generations: fixture.request.scope.generations)
            XCTAssertEqual(original?.historicalRecord, .session(fixture.record))
            let repeatResult = try await fixture.restore()
            XCTAssertEqual(repeatResult, .deferred(.invalidated))
            let events = await fixture.peer.events
            XCTAssertEqual(events, ["acquire", "probe", "release"])
        }
    }

    func testForegroundRevocationOffersNewSignInWithoutReplayingTheRead() async throws {
        try await withFixture(mode: .revoked) { fixture in
            let result = try await fixture.restore()
            XCTAssertEqual(result, .reauthenticationRequired(.rejected))
            let events = await fixture.peer.events
            XCTAssertEqual(events, ["acquire", "probe", "release"])
        }
    }

    func testKnownExpiryPreventsProviderAcquisition() async throws {
        try await withFixture(expiry: .known(RestoreFixture.now)) { fixture in
            let result = try await fixture.restore()
            XCTAssertEqual(result, .reauthenticationRequired(.expired))
            let events = await fixture.peer.events
            XCTAssertTrue(events.isEmpty)
            try await assertUnchanged(fixture)
        }
    }

    func testForeignRealmAndMismatchedObservationDoNotGrantOrRevokeAuthority() async throws {
        for mode: RestorePeer.Mode in [.otherIdentity, .otherAttempt] {
            try await withFixture(mode: mode) { fixture in
                await expect(mode == .otherIdentity ? .userRejected : .staleGeneration, fixture) {
                    _ = try await fixture.restore()
                }
                try await assertUnchanged(fixture)
                let events = await fixture.peer.events
                XCTAssertEqual(events, ["acquire", "probe", "release"])
            }
        }
    }

    func testForeignProviderScopeFailsBeforeAcquisition() async throws {
        try await withFixture(mode: .otherProvider) { fixture in
            await expect(.staleGeneration, fixture) { _ = try await fixture.restore() }
            let events = await fixture.peer.events
            XCTAssertTrue(events.isEmpty)
            try await assertUnchanged(fixture)
        }
    }

    func testDeadlineAndCancellationNeverDeliverASuspendedVerification() async throws {
        for mode: RestorePeer.Mode in [.expire, .cancel] {
            try await withFixture(mode: mode) { fixture in
                let task = Task {
                    await self.expect(mode == .expire ? .deadlineExceeded : .cancelled, fixture) {
                        _ = try await fixture.restore()
                    }
                }
                await task.value
                try await assertUnchanged(fixture)
                let events = await fixture.peer.events
                XCTAssertEqual(events, ["acquire", "probe", "release"])
            }
        }
    }

    func testFailedCleanupRetainsExactOriginalLeaseAndPreventsAdoption() async throws {
        try await withFixture(mode: .cleanupUnknown) { fixture in
            do {
                _ = try await fixture.restore()
                XCTFail("A pending cleanup must not publish authority.")
            } catch let problem as ProviderCleanupRecoveryFailure {
                XCTAssertEqual(problem.cleanupFailure.effectCertainty, .unknown)
                let lastLease = await fixture.peer.lastLease
                XCTAssertNotNil(lastLease)
                XCTAssertEqual(problem.recoveryResourceID, lastLease)
                XCTAssertFalse(String(reflecting: problem).contains("private-restore"))
            }
            try await assertUnchanged(fixture)
        }
    }

    func testUnclassifiedReadFailureIsRedactedAndDoesNotInvalidate() async throws {
        try await withFixture(mode: .readFailure) { fixture in
            await expect(.unavailable, fixture) { _ = try await fixture.restore() }
            try await assertUnchanged(fixture)
            let events = await fixture.peer.events
            XCTAssertEqual(events, ["acquire", "probe", "release"])
        }
    }

    func testFailedOwnerSavePreservesStoredIdentityAndDoesNotAuthorizeALease() async throws {
        for mode: RestorePeer.Mode in [.accepted, .revoked] {
            try await withFixture(mode: mode) { fixture in
                await fixture.peer.afterProbe {
                    await fixture.store.armFaultForTesting(.saveFailedBeforeCommit)
                }
                await expect(.persistenceFailure, fixture) { _ = try await fixture.restore() }
                try await assertUnchanged(fixture)
                await expect(.unavailable, fixture) {
                    _ = try await fixture.owner.lease(fixture.request.scope, purpose: fixture.request.purpose)
                }
            }
        }
    }

    func testChangedSelectionBeforeProbeCannotUseThePriorToken() async throws {
        try await withFixture(mode: .selectionChanged) { fixture in
            await fixture.peer.afterAcquire {
                let state = try await fixture.adapter.read(fixture.request.session, scope: fixture.request.scope,
                    purpose: fixture.request.purpose, operation: fixture.request.operation, deadline: fixture.request.deadline)
                let original = try XCTUnwrap(state.1)
                let retirement = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
                try await fixture.adapter.reject(original, scope: fixture.request.scope, operation: retirement,
                                                  deadline: fixture.request.deadline)
            }
            await expect(.staleGeneration, fixture) { _ = try await fixture.restore() }
            let events = await fixture.peer.events
            XCTAssertEqual(events, ["acquire", "release"])
        }
    }

    private func withFixture(mode: RestorePeer.Mode = .accepted, expiry: SessionExpiryEvidence = .unknown,
                             interaction: InteractionPolicy = .foreground,
                             _ body: (RestoreFixture) async throws -> Void) async throws {
        let fixture = try RestoreFixture(mode: mode, expiry: expiry, interaction: interaction)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        do {
            try await fixture.prepare()
            try await body(fixture)
        } catch {
            try? await fixture.store.close()
            throw error
        }
        try await fixture.store.close()
    }

    private func expect(_ code: FailureCode, _ fixture: RestoreFixture, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed restoration failure.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            if let scope = problem.scope { XCTAssertEqual(scope, fixture.request.scope.scope, file: file, line: line) }
            XCTAssertFalse(String(reflecting: problem).contains("private-restore"), file: file, line: line)
        } catch {
            XCTFail("An unclassified error left the restoration boundary.", file: file, line: line)
        }
    }

    private func assertUnchanged(_ fixture: RestoreFixture) async throws {
        let selection = try await fixture.store.configurationGenerationCheckpoint().committedReceipts
            .first { $0.intent.registration.owner == .accounts }
        XCTAssertEqual(selection?.intent.proposed.ownerRevision, 1)
        XCTAssertEqual(selection?.intent.proposed.generations, fixture.request.scope.generations)
        let stored = try await fixture.store.readHistorical(owner: .accounts, key: .session(fixture.request.session.sessionID),
            scope: fixture.request.scope.scope, generations: fixture.request.scope.generations)
        XCTAssertEqual(stored?.historicalRecord, .session(fixture.record))
    }
}

private struct RestoreFixture: Sendable {
    static let now = Date().addingTimeInterval(60)

    let root: URL
    let store: PrivateStore
    let owner: AccountsRepository
    let adapter: AppleSessionRestorationStore
    let clock = GSAFixtureClock()
    let schema: StoreSchema
    let record: AuthenticationSessionRecord
    let account: AccountRecord
    let request: SessionRestoreAndExpiry.Request
    let peer: RestorePeer

    init(mode: RestorePeer.Mode, expiry: SessionExpiryEvidence, interaction: InteractionPolicy) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTACC0007-\(UUID().uuidString)")
        let scope = try AccountTeamScope(installationID: .init(UUID()), accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1))
        let schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.ownerContinuityWriterSchemaVersion,
            minimumReadableVersion: 1)
        let provider = try ProviderPolicyReference(providerID: .init(rawValue: "private-restore-provider"), revision: .init(rawValue: 2))
        let reference = try SessionReference(sessionID: .init(rawValue: UUID()), accountID: scope.accountID,
            accountGeneration: XCTUnwrap(scope.generations.account), sessionGeneration: XCTUnwrap(scope.generations.session),
            providerPolicy: provider)
        let identity = try VerifiedAppleAccountIdentity(claim: AppleAccountIdentityClaim(realmID: .init(rawValue: "apple"),
            dsid: .init(rawValue: "private-restore-dsid")))
        let token = try SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: Scope(installationID: scope.installationID, accountID: scope.accountID), generations: scope.generations,
            protectionClass: .accountCredential)
        record = try AuthenticationSessionRecord(reference: reference, verifiedIdentity: identity, credentialReference: token,
            installationID: scope.installationID, acquiredAt: Self.now.addingTimeInterval(-60), lastAcceptedAt: nil,
            expiryEvidence: expiry)
        account = try AccountRecord(reference: .init(accountID: scope.accountID, revision: .init(rawValue: 1),
            generation: reference.accountGeneration), installationID: scope.installationID,
            emailLocator: AccountEmailLocator(rawValue: "private-restore@example.invalid"), displayName: "private-restore",
            verifiedIdentity: identity, status: .verified, selectedMembership: nil, credentialReference: nil)
        request = .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())), scope: scope, session: reference,
            purpose: .portalRead, interaction: interaction, deadline: .init(instant: .init(uptimeNanoseconds: 600)))
        let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock)
        let owner = AccountsRepository(store: store, schema: schema, clock: clock)
        self.root = root
        self.schema = schema
        self.store = store
        self.owner = owner
        self.adapter = AppleSessionRestorationStore(store: store, accounts: owner, clock: clock, wallTime: { Self.now })
        self.peer = RestorePeer(request: request, clock: clock, mode: mode)
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: root, installationID: request.scope.installationID, clock: clock)
    }

    func prepare() async throws {
        let original = makeStore()
        _ = try await original.open(schema)
        let publisher = AccountsRepository(store: original, schema: schema, clock: clock)
        let revision = try await original.revision(for: request.scope.scope, generations: request.scope.generations)
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let plan = try OwnerMutationPlan(id: UUID(), owner: .accounts, operation: operation, scope: request.scope.scope,
            generations: request.scope.generations, deadline: request.deadline,
            mutations: [.upsert(.account(account)), .upsert(.session(record))])
        _ = try await publisher.commitAuthenticatedSession(plan, expectedRevision: revision,
            proposed: .init(scope: request.scope.scope, generations: request.scope.generations, ownerRevision: 1),
            scope: request.scope) { record }
        try await original.close()
        _ = try await store.open(schema)
    }

    func restore() async throws -> SessionRestoreAndExpiry.Outcome {
        let workflow = SessionRestoreAndExpiry(anisette: peer, clock: clock, wallTime: { Self.now }, read: { request in
            let (status, binding) = try await adapter.read(request.session, scope: request.scope, purpose: request.purpose,
                operation: request.operation, deadline: request.deadline)
            guard let binding else { return .status(status) }
            return .stored(SessionRestoreAndExpiry.Stored(record: binding.session, revision: binding.revision,
                                                            selectionRevision: binding.selection.ownerRevision))
        }, currentProvider: { _ in peer.scope }, probe: { request, stored, lease in
            try await peer.observe(request, stored: stored, lease: lease)
        }, adopt: { request, stored, observation in
            guard case .accepted(let identity) = observation.result else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: request.operation, scope: request.scope.scope)
            }
            let binding = try await requireBinding(request, stored: stored)
            return try await adapter.accept(identity, for: binding, scope: request.scope, purpose: request.purpose,
                                            operation: request.operation, deadline: request.deadline)
        }, invalidate: { request, stored, _ in
            let binding = try await requireBinding(request, stored: stored)
            try await adapter.reject(binding, scope: request.scope, operation: request.operation, deadline: request.deadline)
        })
        return try await workflow.restore(request)
    }

    private func requireBinding(_ request: SessionRestoreAndExpiry.Request, stored: SessionRestoreAndExpiry.Stored) async throws
    -> AppleSessionRestorationStore.Binding {
        let result = try await adapter.read(request.session, scope: request.scope, purpose: request.purpose,
            operation: request.operation, deadline: request.deadline)
        guard let binding = result.1, binding.session == stored.record, binding.revision == stored.revision,
              binding.selection.ownerRevision == stored.selectionRevision else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: request.operation, scope: request.scope.scope)
        }
        return binding
    }
}

private actor RestorePeer: AnisettePort {
    enum Mode: Equatable, Sendable {
        case accepted, revoked, otherIdentity, otherAttempt, otherProvider, expire, cancel, cleanupUnknown, readFailure, selectionChanged
    }

    let scope: ProviderScope
    private let clock: GSAFixtureClock
    private let mode: Mode
    private var acquired: (@Sendable () async throws -> Void)?
    private var probed: (@Sendable () async -> Void)?
    private(set) var events: [String] = []
    private(set) var lastLease: UUID?

    init(request: SessionRestoreAndExpiry.Request, clock: GSAFixtureClock, mode: Mode) {
        let provider = request.session.providerPolicy
        scope = ProviderScope(installationID: request.scope.installationID, owner: .account(request.scope.accountID),
            revision: ProviderRevision(providerID: provider.providerID,
                configurationRevision: mode == .otherProvider ? .init(rawValue: 3) : provider.revision,
                generation: .init(rawValue: 1)))
        self.mode = mode
        self.clock = clock
    }

    func afterAcquire(_ block: @escaping @Sendable () async throws -> Void) { acquired = block }
    func afterProbe(_ block: @escaping @Sendable () async -> Void) { probed = block }

    func acquire(_ request: AnisetteRequest) async throws -> AnisetteLease {
        try request.validate(currentScope: scope, at: clock.now())
        let result = try AnisetteLease(request: request, headers: AnisetteHeaders(), acquiredAt: clock.now())
        events.append("acquire")
        lastLease = result.leaseID
        try await acquired?()
        return result
    }

    func observe(_ request: SessionRestoreAndExpiry.Request, stored: SessionRestoreAndExpiry.Stored,
                 lease: AnisetteLease) async throws -> SessionRestoreAndExpiry.Observation {
        events.append("probe")
        await probed?()
        if mode == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
        if mode == .expire { clock.advance(to: request.deadline.instant) }
        if mode == .readFailure {
            throw NSError(domain: "private-restore-transport", code: 4, userInfo: [NSLocalizedDescriptionKey: "private-restore-token"])
        }
        let identity = try mode == .otherIdentity
            ? AppleAccountIdentityClaim(realmID: .init(rawValue: "other"), dsid: stored.record.verifiedIdentity.claim.dsid)
            : stored.record.verifiedIdentity.claim
        let operation = mode == .otherAttempt
            ? OperationIdentity(operationID: request.operation.operationID, attemptID: .init(UUID())) : request.operation
        return .init(operation: operation, session: request.session, scope: request.scope, provider: scope, leaseID: lease.leaseID,
                     result: mode == .revoked ? .rejected : .accepted(identity))
    }

    func release(_ lease: AnisetteLease) throws {
        guard lastLease == lease.leaseID else { throw AccountRepositoryFailure.make(.staleGeneration) }
        events.append("release")
        if mode == .cleanupUnknown { throw AccountRepositoryFailure.make(.unknownOutcome, operation: lease.operation) }
    }

    func configure(_ candidate: ProviderConfiguration) async throws -> ProviderRevision {
        throw AccountRepositoryFailure.make(.invariantViolation)
    }
    func invalidate(_ scope: ProviderScope, reason: ProviderInvalidation) async {}
    func stageTransfer(_ candidate: AnisetteTransferCandidate) async throws -> OwnerApprovedProviderBatch {
        throw AccountRepositoryFailure.make(.invariantViolation)
    }
    func reset(_ scope: ProviderScope, retention: ADIRetention) async throws {
        throw AccountRepositoryFailure.make(.invariantViolation)
    }
}
