import ByStoreDomain
@_spi(RemoteAccountComposition) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import Security
import XCTest

@MainActor
final class BSTACC0003Tests: XCTestCase {
    func testFreshProofAndProvisioningPrecedeVaultAndAtomicOwnerPublication() async throws {
        try await withFixture { fixture in
            let result = try await fixture.signIn()
            guard case .signedIn(let account) = result else { return XCTFail("Expected a published account.") }
            XCTAssertEqual(account.reference.accountID, fixture.input.scope.accountID)
            XCTAssertEqual(account.verifiedIdentity?.claim, fixture.exchange.reply.identity)
            XCTAssertEqual(account.status, .verified)
            XCTAssertNil(account.selectedMembership)
            XCTAssertEqual(fixture.keychain.count, 1)
            let live = try await fixture.owner.lease(fixture.input.scope, purpose: .portalRead)
            XCTAssertEqual(live.reference.sessionID, fixture.exchange.reply.sessionID)
            XCTAssertEqual(live.scope, fixture.input.scope)
            let stored = try await fixture.owner.account(account.reference, scope: fixture.input.scope)
            XCTAssertNil(stored?.credentialReference)
            let events = await fixture.events.names
            XCTAssertEqual(events, ["acquire", "begin", "complete", "verified", "provision", "release", "discard"])
            XCTAssertEqual(fixture.exchange.prepublicationObservations, [0])
            assertRedacted(account)
            try await fixture.store.close()

            let reopened = fixture.makeStore()
            _ = try await reopened.open(fixture.schema)
            let owner = AccountsRepository(store: reopened, schema: fixture.schema, clock: fixture.gsa.clock)
            let status = try await owner.restore(live.reference, scope: fixture.input.scope)
            XCTAssertEqual(status, .storedUnverified(live.reference))
            await expect(.unavailable, fixture) { _ = try await owner.lease(fixture.input.scope, purpose: .portalRead) }
            try await reopened.close()
        }
    }

    func testInvalidCredentialsDoNotReachVerifiedResponseOrPersistence() async throws {
        try await withFixture(mode: .denied) { fixture in
            await expect(.userRejected, fixture) { _ = try await fixture.signIn() }
            try await assertNoPublication(fixture)
            let events = await fixture.events.names
            XCTAssertEqual(events, ["acquire", "begin", "complete", "release"])
        }
    }

    func testWrongProofCannotResolveOrProvisionAToken() async throws {
        try await withFixture(mode: .badProof) { fixture in
            await expect(.integrityFailure, fixture) { _ = try await fixture.signIn() }
            try await assertNoPublication(fixture)
            let events = await fixture.events.names
            XCTAssertEqual(events, ["acquire", "begin", "complete", "release"])
        }
    }

    func testFailedTransportCannotProduceAVerifiedSession() async throws {
        try await withFixture(mode: .transportFailure) { fixture in
            await expect(.unavailable, fixture) { _ = try await fixture.signIn() }
            try await assertNoPublication(fixture)
            let events = await fixture.events.names
            XCTAssertEqual(events, ["acquire", "begin", "complete", "release"])
        }
    }

    func testProtectedResponseIntegrityFailureAfterValidProofCannotPublish() async throws {
        try await withFixture(mode: .rejectedResponse) { fixture in
            await expect(.integrityFailure, fixture) { _ = try await fixture.signIn() }
            try await assertNoPublication(fixture)
            let events = await fixture.events.names
            XCTAssertEqual(events, ["acquire", "begin", "complete", "verified", "release"])
        }
    }

    func testRepairRetainsExactAttemptAndNeverPublishes() async throws {
        try await withFixture(mode: .repair) { fixture in
            let result = try await fixture.signIn()
            guard case .interactionRequired(let update) = result,
                  case .repairRequired(let repair) = update.progress else { return XCTFail("Expected a repair requirement.") }
            XCTAssertEqual(update.revision, 1)
            XCTAssertEqual(repair.operation, fixture.input.operation)
            XCTAssertEqual(repair.scope, fixture.input.scope)
            XCTAssertEqual(repair.deadline, fixture.input.deadline)
            try await assertNoPublication(fixture)
            assertRedacted(update)
        }
    }

    func testUnacceptedRealmAndForeignCredentialAreDiscardedBeforeProvision() async throws {
        for mode: SignInExchange.Mode in [.otherRealm, .foreignToken] {
            try await withFixture(mode: mode) { fixture in
                await expect(mode == .otherRealm ? .userRejected : .staleGeneration, fixture) {
                    _ = try await fixture.signIn()
                }
                try await assertNoPublication(fixture)
                let events = await fixture.events.names
                XCTAssertEqual(events, ["acquire", "begin", "complete", "verified", "discard", "release"])
            }
        }
    }

    func testProvisioningFailurePreservesExistingAccountAndLiveSession() async throws {
        try await withFixture { fixture in
            guard case .signedIn(let account) = try await fixture.signIn() else { return XCTFail("Expected first login.") }
            let old = try await fixture.owner.lease(fixture.input.scope, purpose: .portalRead)
            let next = try fixture.newAttempt(mode: .provisioningFailure)
            let before = try await fixture.store.revision(for: fixture.input.scope.scope, generations: fixture.input.scope.generations)
            await expect(.unavailable, next) { _ = try await next.signIn() }
            let after = try await fixture.store.revision(for: fixture.input.scope.scope, generations: fixture.input.scope.generations)
            XCTAssertEqual(after, before)
            let stillCurrent = try await fixture.owner.lease(fixture.input.scope, purpose: .portalRead)
            XCTAssertEqual(stillCurrent, old)
            let persisted = try await fixture.owner.account(account.reference, scope: fixture.input.scope)
            XCTAssertEqual(persisted?.verifiedIdentity, account.verifiedIdentity)
            XCTAssertEqual(fixture.keychain.count, 1)
        }
    }

    func testPreviouslyVerifiedAccountRejectsDifferentDSIDWithSameEmail() async throws {
        try await withFixture { fixture in
            guard case .signedIn = try await fixture.signIn() else { return XCTFail("Expected first login.") }
            let next = try fixture.newAttempt(mode: .otherDSID)
            await expect(.userRejected, next) { _ = try await next.signIn() }
            let live = try await fixture.owner.lease(fixture.input.scope, purpose: .portalRead)
            XCTAssertEqual(live.reference.sessionID, fixture.exchange.reply.sessionID)
            XCTAssertEqual(fixture.keychain.count, 1)
        }
    }

    func testCancellationAndExpiryAfterProviderReadPreventTheExchangeAndRelease() async throws {
        for mode: SignInProvider.Mode in [.cancel, .expire] {
            try await withFixture(providerMode: mode) { fixture in
                let task = Task {
                    await self.expect(mode == .cancel ? .cancelled : .deadlineExceeded, fixture) {
                        _ = try await fixture.signIn()
                    }
                }
                await task.value
                try await assertNoPublication(fixture)
                let events = await fixture.events.names
                XCTAssertEqual(events, ["acquire", "release"])
            }
        }
    }

    func testChangedProviderGenerationAndReleaseFailureDoNotPublish() async throws {
        for mode: SignInProvider.Mode in [.changeOnRelease, .releaseUncertain] {
            try await withFixture(providerMode: mode) { fixture in
                if mode == .changeOnRelease {
                    await expect(.staleGeneration, fixture) { _ = try await fixture.signIn() }
                } else {
                    do {
                        _ = try await fixture.signIn()
                        XCTFail("Uncertain release cannot publish a sign-in.")
                    } catch let problem as ProviderCleanupRecoveryFailure {
                        XCTAssertEqual(problem.cleanupFailure.code, .unknownOutcome)
                        let leaseID = await fixture.provider.issuedID
                        XCTAssertEqual(problem.recoveryResourceID, leaseID)
                    }
                }
                try await assertNoPublication(fixture)
                let events = await fixture.events.names
                XCTAssertEqual(events, ["acquire", "begin", "complete", "verified", "provision", "release", "discard"])
            }
        }
    }

    func testProviderAcquisitionUncertaintyRetainsTheOriginalAttempt() async throws {
        try await withFixture(providerMode: .acquireUncertain) { fixture in
            do {
                _ = try await fixture.signIn()
                XCTFail("An uncertain provider acquisition cannot sign in.")
            } catch let problem as ProviderAcquisitionRecoveryFailure {
                XCTAssertEqual(problem.operationID, fixture.input.operation.operationID)
                XCTAssertEqual(problem.attemptID, fixture.input.operation.attemptID)
                XCTAssertEqual(problem.primaryFailure.effectCertainty, .unknown)
                assertRedacted(problem)
            }
            try await assertNoPublication(fixture)
            let events = await fixture.events.names
            XCTAssertEqual(events, ["acquire"])
        }
    }

    func testFailedAuthenticationPreservesUncertainLeaseCleanupIdentity() async throws {
        try await withFixture(mode: .denied, providerMode: .releaseUncertain) { fixture in
            do {
                _ = try await fixture.signIn()
                XCTFail("An unsuccessful attempt and release cannot sign in.")
            } catch let problem as ProviderCleanupRecoveryFailure {
                XCTAssertEqual(problem.primaryFailure.code, .userRejected)
                XCTAssertEqual(problem.cleanupFailure.effectCertainty, .unknown)
                let leaseID = await fixture.provider.issuedID
                XCTAssertNotNil(leaseID)
                XCTAssertEqual(problem.recoveryResourceID, leaseID)
                assertRedacted(problem)
            }
            try await assertNoPublication(fixture)
        }
    }

    func testKnownTokenStoreFailureDoesNotPublishAccountOrSession() async throws {
        try await withFixture { fixture in
            fixture.keychain.denyInsertion()
            await expect(.unavailable, fixture) { _ = try await fixture.signIn() }
            try await assertNoPublication(fixture)
        }
    }

    func testUnknownVaultWriteRetainsProtectedCandidateWithoutPublishing() async throws {
        try await withFixture { fixture in
            fixture.keychain.interruptReadbackAfterInsertion()
            await expect(.unknownOutcome, fixture) { _ = try await fixture.signIn() }
            try await assertNoPublication(fixture, protectedCandidates: 1)
            let events = await fixture.events.names
            XCTAssertEqual(events, ["acquire", "begin", "complete", "verified", "provision", "release", "discard"])
        }
    }

    func testUncertainPublicationRequiresExactOwnerReconciliation() async throws {
        try await withFixture { fixture in
            await fixture.store.armAccountSelectionPublicationFaultForTesting(.unknownAfterSave)
            await expect(.unknownOutcome, fixture) { _ = try await fixture.signIn() }
            XCTAssertEqual(fixture.keychain.count, 1)
            await expect(.unavailable, fixture) { _ = try await fixture.owner.lease(fixture.input.scope, purpose: .portalRead) }
            let pending = try await fixture.store.configurationGenerationCheckpoint().state.pending
            XCTAssertEqual(pending?.intent.mutationOperation, fixture.input.operation)
            XCTAssertNotNil(pending?.ownerCommit)

            let unrelated = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
            await expect(.unavailable, fixture, correlatesTo: unrelated) {
                _ = try await fixture.owner.reconcile(unrelated)
            }
            try await fixture.store.close()
            let reopened = fixture.makeStore()
            _ = try await reopened.open(fixture.schema)
            let owner = AccountsRepository(store: reopened, schema: fixture.schema, clock: fixture.gsa.clock)
            let readback = try await owner.reconcile(fixture.input.operation)
            XCTAssertEqual(readback.ownerCommit, pending?.ownerCommit)
            XCTAssertEqual(readback.intent.mutationOperation, fixture.input.operation)
            let reference = try SessionReference(sessionID: fixture.exchange.reply.sessionID,
                accountID: fixture.input.scope.accountID, accountGeneration: XCTUnwrap(fixture.input.scope.generations.account),
                sessionGeneration: XCTUnwrap(fixture.input.scope.generations.session), providerPolicy: fixture.input.providerPolicy)
            let restored = try await owner.restore(reference, scope: fixture.input.scope)
            XCTAssertEqual(restored, .storedUnverified(reference))
            await expect(.unavailable, fixture) { _ = try await owner.lease(fixture.input.scope, purpose: .portalRead) }
            try await reopened.close()
        }
    }

    func testHeadlessInputIsRejectedBeforeProviderAcquisition() async throws {
        try await withFixture { fixture in
            let input = LoginInput(operation: fixture.input.operation, scope: fixture.input.scope,
                emailLocator: fixture.input.emailLocator, password: fixture.input.password,
                providerPolicy: fixture.input.providerPolicy, deadline: fixture.input.deadline,
                interactionPolicy: .backgroundReadOnly)
            await expect(.userRejected, fixture) { _ = try await fixture.workflow().signIn(input) }
            try await assertNoPublication(fixture)
            let events = await fixture.events.names
            XCTAssertTrue(events.isEmpty)
        }
    }

    private func withFixture(mode: SignInExchange.Mode = .accepted, providerMode: SignInProvider.Mode = .ready,
                             _ body: (SignInFixture) async throws -> Void) async throws {
        let fixture = try SignInFixture(mode: mode, providerMode: providerMode)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await fixture.store.open(fixture.schema)
        do {
            try await body(fixture)
        } catch {
            try? await fixture.store.close()
            throw error
        }
        try await fixture.store.close()
    }

    private func expect(_ code: FailureCode, _ fixture: SignInFixture, correlatesTo: OperationIdentity? = nil,
                        _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed sign-in failure.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            if let operation = problem.operationID {
                XCTAssertEqual(operation, (correlatesTo ?? fixture.input.operation).operationID, file: file, line: line)
            }
            assertRedacted(problem)
        } catch {
            XCTFail("An unclassified error left the sign-in boundary.", file: file, line: line)
        }
    }

    private func assertNoPublication(_ fixture: SignInFixture, protectedCandidates: Int = 0) async throws {
        let checkpoint = try await fixture.store.configurationGenerationCheckpoint()
        XCTAssertTrue(checkpoint.committedReceipts.allSatisfy { $0.intent.registration.owner != .accounts })
        XCTAssertNil(checkpoint.state.pending)
        XCTAssertEqual(fixture.keychain.count, protectedCandidates)
        await expect(.unavailable, fixture) { _ = try await fixture.owner.lease(fixture.input.scope, purpose: .portalRead) }
    }

    private func assertRedacted<Value>(_ value: Value) {
        for text in [String(describing: value), String(reflecting: value)] {
            XCTAssertFalse(text.contains("private-fixture"))
            XCTAssertFalse(text.contains("private-apple"))
            XCTAssertFalse(text.contains("1199900123456"))
        }
    }
}

struct SignInFixture: Sendable {
    let gsa: GSAFixture
    let root: URL
    let input: LoginInput
    let store: PrivateStore
    let schema: StoreSchema
    let owner: AccountsRepository
    let events: SignInEvents
    let exchange: SignInExchange
    let provider: SignInProvider
    let keychain: SignInKeychain

    init(mode: SignInExchange.Mode, providerMode: SignInProvider.Mode,
         schemaVersion: UInt32 = PrivateStore.ownerContinuityWriterSchemaVersion, root: URL? = nil) throws {
        let gsa = try GSAFixture()
        let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("BSTACC0003-\(UUID().uuidString)")
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()),
            version: schemaVersion, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: gsa.input.scope.installationID, clock: gsa.clock)
        try self.init(gsa: gsa, input: gsa.input, root: root, schema: schema, store: store,
            owner: AccountsRepository(store: store, schema: schema, clock: gsa.clock), keychain: SignInKeychain(),
            mode: mode, providerMode: providerMode)
    }

    private init(gsa: GSAFixture, input: LoginInput, root: URL, schema: StoreSchema, store: PrivateStore,
                 owner: AccountsRepository, keychain: SignInKeychain, mode: SignInExchange.Mode,
                 providerMode: SignInProvider.Mode) throws {
        let events = SignInEvents()
        let provider = SignInProvider(input: input, events: events, clock: gsa.clock, mode: providerMode)
        self.gsa = gsa
        self.input = input
        self.root = root
        self.schema = schema
        self.store = store
        self.owner = owner
        self.events = events
        self.keychain = keychain
        self.provider = provider
        exchange = try SignInExchange(input: input, scope: provider.initial, events: events, keychain: keychain, mode: mode)
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: root, installationID: input.scope.installationID, clock: gsa.clock)
    }

    func newAttempt(mode: SignInExchange.Mode) throws -> Self {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let prior = try XCTUnwrap(input.scope.generations.session)
        let scope = try AccountTeamScope(installationID: input.scope.installationID, accountID: input.scope.accountID,
            accountGeneration: XCTUnwrap(input.scope.generations.account),
            sessionGeneration: SessionGeneration(rawValue: prior.rawValue + 1))
        let token = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .accounts, purpose: .accountCredential,
            operation: operation, scope: scope.scope, generations: scope.generations, deadline: input.deadline)
        let next = LoginInput(operation: operation, scope: scope, emailLocator: input.emailLocator,
            password: token, providerPolicy: input.providerPolicy, deadline: input.deadline, interactionPolicy: .foreground)
        return try Self(gsa: gsa, input: next, root: root, schema: schema, store: store, owner: owner,
            keychain: keychain, mode: mode, providerMode: .ready)
    }

    func workflow() throws -> AppleCredentialSignIn<AppleAuthenticationAdapter.Prepared> {
        let vault = try ScopedVault(keychain: keychain, clock: gsa.clock, inputAccess: exchange)
        let selectedProof: ScopedGSAProofAdapter
        if input == gsa.input {
            selectedProof = gsa.adapter()
        } else {
            let authority = try VaultScope(owner: .accounts, operation: input.operation, scope: input.scope.scope,
                generations: input.scope.generations, allowedActions: [.borrow], allowedPurposes: [.accountCredential],
                deadline: input.deadline)
            selectedProof = ScopedGSAProofAdapter(vault: GSAFixtureVault(expected: input.password, authorization: authority),
                current: { _ in (input.scope, input.providerPolicy) }, clock: gsa.clock,
                makeClient: { SignInProofClient() }, derivePassword: { _, _ in Data(repeating: 1, count: 32) })
        }
        let adapter = AppleAuthenticationAdapter(proof: selectedProof, exchange: exchange, vault: vault, store: store,
            accounts: owner, realm: .init(rawValue: "apple"), clock: gsa.clock, wallTime: { Date() },
            currentProvider: { _ in await provider.scope })
        return AppleCredentialSignIn(anisette: provider, clock: gsa.clock,
            current: { _ in (input.scope, await provider.scope) },
            authenticate: { input, request, lease in
                switch try await adapter.prepare(input, request: request, lease: lease) {
                case .authenticated(let candidate): .authenticated(candidate)
                case .interactionRequired(let update): .interactionRequired(update)
                }
            },
            publish: { try await adapter.publish($0, prepared: $1) },
            discard: { await adapter.discard($0) })
    }

    func signIn() async throws -> AppleCredentialSignIn<AppleAuthenticationAdapter.Prepared>.Outcome {
        try await workflow().signIn(input)
    }
}

actor SignInEvents {
    var names: [String] = []
    func append(_ name: String) { names.append(name) }
}

actor SignInProvider: AnisettePort {
    enum Mode: Equatable, Sendable { case ready, cancel, expire, changeOnRelease, acquireUncertain, releaseUncertain }
    nonisolated let initial: ProviderScope
    private(set) var scope: ProviderScope
    private(set) var issuedID: UUID?
    private let events: SignInEvents
    private let clock: GSAFixtureClock
    private let mode: Mode

    init(input: LoginInput, events: SignInEvents, clock: GSAFixtureClock, mode: Mode) {
        initial = ProviderScope(installationID: input.scope.installationID, owner: .loginAttempt(input.operation.attemptID),
            revision: ProviderRevision(providerID: input.providerPolicy.providerID,
                configurationRevision: input.providerPolicy.revision, generation: .init(rawValue: 1)))
        scope = initial
        self.events = events
        self.clock = clock
        self.mode = mode
    }

    func acquire(_ request: AnisetteRequest) async throws -> AnisetteLease {
        try request.validate(currentScope: scope, at: clock.now())
        let lease = try AnisetteLease(request: request, headers: AnisetteHeaders(), acquiredAt: clock.now())
        await events.append("acquire")
        if mode == .acquireUncertain {
            throw ProviderAcquisitionRecoveryFailure(primaryFailure: AccountRepositoryFailure.make(.unknownOutcome,
                operation: request.operation), operation: request.operation)
        }
        issuedID = lease.leaseID
        if mode == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
        if mode == .expire { clock.advance(to: request.deadline.instant) }
        return lease
    }

    func release(_ lease: AnisetteLease) async throws {
        guard lease.scope == scope else { throw AccountRepositoryFailure.make(.staleGeneration) }
        await events.append("release")
        if mode == .releaseUncertain { throw AccountRepositoryFailure.make(.unknownOutcome, operation: lease.operation) }
        if mode == .changeOnRelease {
            scope = ProviderScope(installationID: scope.installationID, owner: scope.owner,
                revision: ProviderRevision(providerID: scope.providerID,
                    configurationRevision: scope.revision.configurationRevision, generation: .init(rawValue: 2)))
        }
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

final class SignInExchange: AppleCredentialExchange, VaultSecretInputAccess, @unchecked Sendable {
    enum Mode: Equatable, Sendable {
        case transportFailure, rejectedResponse
        case accepted, denied, badProof, challenge, repair, otherRealm, foreignToken, provisioningFailure, otherDSID
    }

    let reply: AppleAuthenticationAdapter.Reply
    private let mode: Mode
    private let events: SignInEvents
    private let keychain: SignInKeychain
    private let lock = NSLock()
    private var consumed = false
    private var provisionCounts: [Int] = []

    var prepublicationObservations: [Int] { lock.withLock { provisionCounts } }

    init(input: LoginInput, scope: ProviderScope, events: SignInEvents, keychain: SignInKeychain, mode: Mode) throws {
        self.events = events
        self.mode = mode
        self.keychain = keychain
        let identity = try AppleAccountIdentityClaim(realmID: .init(rawValue: mode == .otherRealm ? "other" : "apple"),
            dsid: .init(rawValue: mode == .otherDSID ? "1199900654321" : "1199900123456"))
        let token = SecretInput(id: UUID(), issuer: .accounts, intendedConsumer: .accounts, purpose: .accountCredential,
            operation: mode == .foreignToken ? OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID())) : input.operation,
            scope: input.scope.scope, generations: input.scope.generations, deadline: input.deadline)
        reply = .init(operation: input.operation, scope: input.scope, provider: scope, identity: identity, token: token,
            sessionID: .init(rawValue: UUID()), displayName: "private-apple-account", observedAt: Date(), expiry: .unknown)
    }

    func begin(_ publicKey: Data, profiles: [ScopedGSAProofAdapter.PasswordProfile],
               input: LoginInput, lease: AnisetteLease) async throws -> ScopedGSAProofAdapter.ServerChallenge {
        await events.append("begin")
        guard publicKey == GSAFixture.publicValue, profiles == [.s2k, .s2kFO] else {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: input.operation)
        }
        return GSAFixture.challenge
    }

    func complete(_ clientProof: Data, input: LoginInput, lease: AnisetteLease) async throws -> Data {
        await events.append("complete")
        if mode == .transportFailure { throw URLError(.secureConnectionFailed) }
        guard mode != .denied else { throw AccountRepositoryFailure.make(.userRejected, operation: input.operation) }
        guard clientProof == GSAFixture.clientProof else { throw AccountRepositoryFailure.make(.integrityFailure) }
        return mode == .badProof ? Data(count: 32) : GSAFixture.validServerProof
    }

    func resolve(_ verified: ScopedGSAProofAdapter.VerifiedSession, input: LoginInput,
                 lease: AnisetteLease) async throws -> AppleAuthenticationAdapter.Response {
        guard verified.operation == input.operation, verified.scope == input.scope else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: input.operation)
        }
        await events.append("verified")
        // The authorized transport reports response integrity independently of M2.
        if mode == .rejectedResponse {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: input.operation)
        }
        if mode == .repair {
            let repair = AccountRepairRequirement(id: UUID(), operation: input.operation, scope: input.scope,
                reason: .termsReview, deadline: input.deadline)
            return .interactionRequired(try AccountChallengeProgress(operation: input.operation,
                scope: input.scope, revision: 1, progress: .repairRequired(repair)))
        }
        if mode == .challenge {
            let challenge = try ChallengeID(rawValue: UUID(), operation: input.operation, scope: input.scope,
                kind: .twoFactor, permittedMethods: [.pushedCode], deadline: input.deadline)
            return .interactionRequired(try AccountChallengeProgress(operation: input.operation,
                scope: input.scope, revision: 1, progress: .waiting(challenge)))
        }
        return .authenticated(reply)
    }

    func provision(_ reply: AppleAuthenticationAdapter.Reply, input: LoginInput,
                   lease: AnisetteLease) async throws -> [TeamMembershipSnapshot] {
        await events.append("provision")
        lock.withLock { provisionCounts.append(keychain.count) }
        if mode == .provisioningFailure { throw AccountRepositoryFailure.make(.unavailable, operation: input.operation) }
        return []
    }

    func discard(operation: OperationIdentity, scope: AccountTeamScope) async {
        if reply.token.operation == operation, reply.scope == scope {
            lock.withLock { consumed = true }
        }
        await events.append("discard")
    }

    func withSecretInput(_ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
                         using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void) throws {
        try lock.withLock {
            guard input == reply.token, !consumed, authorization.allowedActions == [.store] else {
                throw AccountRepositoryFailure.make(.staleGeneration)
            }
            consumed = true
            let bytes = Data("private-apple-service-token".utf8)
            try bytes.withUnsafeBytes { try body($0, VaultInputBinding(issuer: .accounts)) }
        }
    }
}

final class SignInKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "org.bystore.tests.BSTACC0003")
    private let lock = NSLock()
    private var items: [String: ScopedVaultKeychainRecord] = [:]
    private var denied = false
    private var uncertainInsertion = false

    var count: Int { lock.withLock { items.count } }
    func denyInsertion() { lock.withLock { denied = true } }
    func interruptReadbackAfterInsertion() { lock.withLock { uncertainInsertion = true } }
    func launchPresenceStatus() -> OSStatus { count == 0 ? errSecItemNotFound : errSecSuccess }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard !denied else { return .status(errSecInteractionNotAllowed) }
            guard items[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier, account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, synchronizable: false, accessGroup: nil)
            items[account] = ScopedVaultKeychainRecord(metadata: metadata, secret: Data(secret), attributes: attributes)
            return uncertainInsertion
                ? .uncertainAfterPossibleCommit(errSecInteractionNotAllowed) : .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            guard !uncertainInsertion else { return .failure(errSecInteractionNotAllowed) }
            guard var item = items[account] else { return .failure(errSecItemNotFound) }
            if !includeSecret { item.secret = nil }
            return .success(item)
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock { items.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess }
    }
}

private final class SignInProofClient: ScopedGSAProofAdapter.Client {
    func begin() -> Data? { GSAFixture.publicValue }
    func respond(username: String, passwordKey: Data, challenge: ScopedGSAProofAdapter.ServerChallenge) -> Data? {
        GSAFixture.clientProof
    }
    func sessionKey() -> Data? { GSAFixture.key }
}
