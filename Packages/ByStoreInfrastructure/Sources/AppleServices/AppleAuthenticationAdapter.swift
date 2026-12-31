import ByStoreDomain
import Foundation

/// The selected, approved Apple transport supplies one transcript and its protected response.
/// A transport must bound replies, use verified TLS and preserve the request identity and deadline.
/// Validating and using a response, resolving scope and publishing belong to M03.
protocol AppleCredentialExchange: Sendable {
    func begin(_ publicKey: Data, profiles: [ScopedGSAProofAdapter.PasswordProfile],
               input: LoginInput, lease: AnisetteLease) async throws -> ScopedGSAProofAdapter.ServerChallenge
    func complete(_ clientProof: Data, input: LoginInput, lease: AnisetteLease) async throws -> Data
    func resolve(_ verified: ScopedGSAProofAdapter.VerifiedSession, input: LoginInput,
                 lease: AnisetteLease) async throws -> AppleAuthenticationAdapter.Response
    func provision(_ reply: AppleAuthenticationAdapter.Reply, input: LoginInput,
                   lease: AnisetteLease) async throws -> [TeamMembershipSnapshot]
    /// Consumes any remaining ephemeral input without deleting a stored credential.
    func discard(operation: OperationIdentity, scope: AccountTeamScope) async
}

/// M03's privileged adapter. The published value contains the account snapshot only.
/// The verified proof and credential input stay inside the account owner.
@_spi(RemoteAccountComposition)
public struct AppleAuthenticationAdapter: Sendable {
    struct Reply: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let operation: OperationIdentity
        let scope: AccountTeamScope
        let provider: ProviderScope
        let identity: AppleAccountIdentityClaim
        let token: SecretInput
        let sessionID: SessionID
        let displayName: String?
        let observedAt: Date
        let expiry: SessionExpiryEvidence

        var description: String { "AppleAuthenticationAdapter.Reply(<redacted>)" }
        var debugDescription: String { description }
    }

    enum Response: Sendable {
        case authenticated(Reply)
        case interactionRequired(AccountChallengeProgress)
    }

    public enum Preparation: Sendable {
        case authenticated(Prepared)
        case interactionRequired(AccountChallengeProgress)
    }

    public struct Prepared: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate let reply: Reply
        fileprivate let binding: Binding
        fileprivate let account: AccountRecord
        fileprivate let snapshot: AccountSnapshot
        fileprivate let memberships: [TeamMembershipSnapshot]

        public var description: String { "AppleAuthenticationAdapter.Prepared(<redacted>)" }
        public var debugDescription: String { description }
    }

    fileprivate struct Binding: Equatable, Sendable {
        let expectedRevision: StoreRevision
        let selected: ConfigurationGenerationOwnerState?
        let prior: AccountRecord?
    }

    let proof: ScopedGSAProofAdapter
    let exchange: any AppleCredentialExchange
    let vault: ScopedVault
    let store: PrivateStore
    let accounts: AccountsRepository
    let realm: AppleRealmID
    let clock: any MonotonicClock
    let wallTime: @Sendable () -> Date
    let currentProvider: @Sendable (LoginInput) async throws -> ProviderScope

    /// Application assembly may use the adapter only with its original opened writer.
    public func usesStore(_ expected: PrivateStore) -> Bool { store === expected }

    public func sessionLease(_ scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        try await accounts.lease(scope, purpose: purpose)
    }

    public func validatePortalSession(_ session: SessionLease) async throws {
        try await accounts.validatePortalSession(session)
    }

    public func validateProvisioningSession(_ session: SessionLease) async throws {
        guard session.purpose == .provisioning else {
            throw AccountRepositoryFailure.make(.userRejected, scope: session.scope.scope)
        }
        try await accounts.validateCurrentSession(session)
    }

    public func signingAccount(_ session: SessionLease) async throws -> AccountSnapshot {
        try await accounts.signingAccount(session)
    }

    /// Both owners retain access through the original startup assembly and its one vault.
    @_spi(PortalComposition)
    public func signingIdentities(store: PrivateStore, schema: StoreSchema, vault: ScopedVault,
                                  owner: AccountTeamScope, transport: ApplicationPortalTransport,
                                  decisions: any DecisionPort, files: ProtectedFileStore,
                                  inputs: any VaultSecretInputAccess) throws -> IdentitiesRepository {
        guard usesStore(store), self.vault === vault else {
            throw AccountRepositoryFailure.make(.staleGeneration)
        }
        let revocations: IdentityCertificateRevocationServices?
        if transport.admitsMutation(in: store, schema: schema), let portal = transport.port as? SideSignPortalAdapter {
            revocations = IdentityCertificateRevocationServices(portal: portal, authority: accounts, clock: clock)
        } else {
            revocations = nil
        }
        return IdentitiesRepository(store: store, schema: schema, certificateVault: vault,
            decisionPort: decisions, exportFiles: files, exportInput: inputs, accounts: nil,
            certificateRevocation: revocations, accountLease: { [accounts] in try await accounts.lease($0, purpose: $1) },
            handoffAuthority: .init(accounts: accounts, scope: owner))
    }

    public func prepare(_ input: LoginInput, request: AnisetteRequest, lease: AnisetteLease) async throws -> Preparation {
        try check(input)
        try input.validate(at: clock.now())
        guard input.interactionPolicy == .foreground,
              request.operation == input.operation, request.deadline == input.deadline,
              request.scope.owner == .loginAttempt(input.operation.attemptID),
              request.scope.installationID == input.scope.installationID,
              request.scope.providerID == input.providerPolicy.providerID,
              request.scope.revision.configurationRevision == input.providerPolicy.revision else {
            throw failure(.staleGeneration, input)
        }
        try lease.validate(request: request, currentScope: try await currentProvider(input), at: clock.now())
        let before = try await binding(for: input)
        let authorization = try VaultScope(owner: .accounts, operation: input.operation, scope: input.scope.scope,
            generations: input.scope.generations, allowedActions: [.borrow], allowedPurposes: [.accountCredential],
            deadline: input.deadline)
        let verified = try await proof.verify(input, authorization: authorization, begin: { publicKey, profiles in
            try await requireCurrent(request.scope, binding: before, input: input)
            return try await exchange.begin(publicKey, profiles: profiles, input: input, lease: lease)
        }, complete: { clientProof in
            try await requireCurrent(request.scope, binding: before, input: input)
            return try await exchange.complete(clientProof, input: input, lease: lease)
        })
        try await requireCurrent(request.scope, binding: before, input: input)
        switch try await exchange.resolve(verified, input: input, lease: lease) {
        case .interactionRequired(let progress):
            try await requireCurrent(request.scope, binding: before, input: input)
            return .interactionRequired(progress)
        case .authenticated(let reply):
            do {
                try await requireCurrent(request.scope, binding: before, input: input)
                try validate(reply, provider: request.scope, prior: before.prior, input: input)
                let memberships = try await exchange.provision(reply, input: input, lease: lease)
                try await requireCurrent(request.scope, binding: before, input: input)
                let current = try account(reply, prior: before.prior, memberships: memberships, input: input)
                let snapshot = try current.snapshot(memberships: memberships)
                return .authenticated(Prepared(reply: reply, binding: before, account: current,
                    snapshot: snapshot, memberships: memberships))
            } catch {
                await exchange.discard(operation: input.operation, scope: input.scope)
                throw error
            }
        }
    }

    public func discard(_ prepared: Prepared) async {
        await exchange.discard(operation: prepared.reply.operation, scope: prepared.reply.scope)
    }

    public func publish(_ input: LoginInput, prepared: Prepared) async throws -> AccountSnapshot {
        let reply = prepared.reply
        try await requireCurrent(reply.provider, binding: prepared.binding, input: input)
        try validate(reply, provider: reply.provider, prior: prepared.binding.prior, input: input)
        let mutations = try await membershipMutations(prepared.memberships, for: input)
        try await requireCurrent(reply.provider, binding: prepared.binding, input: input)
        let token = reply.token
        let authorization = try VaultScope(owner: .accounts, operation: input.operation, scope: token.scope,
            generations: token.generations, allowedActions: [.store], allowedPurposes: [.accountCredential],
            deadline: token.deadline)
        let receipt = try await vault.vault(.store(token, protectionClass: .accountCredential), authorization: authorization)
        let reference: SecretRef
        switch receipt.outcome {
        case .stored(let stored): reference = stored
        case .partial(let problem), .unknown(let problem): throw problem
        default: throw failure(.unknownOutcome, input)
        }

        let planID = UUID()
        do {
            try await requireCurrent(reply.provider, binding: prepared.binding, input: input)
            let session = try AuthenticationSessionRecord(
                reference: SessionReference(sessionID: reply.sessionID, accountID: input.scope.accountID,
                    accountGeneration: prepared.account.reference.generation,
                    sessionGeneration: sessionGeneration(input), providerPolicy: input.providerPolicy),
                verifiedIdentity: VerifiedAppleAccountIdentity(claim: reply.identity), credentialReference: reference,
                installationID: input.scope.installationID, acquiredAt: reply.observedAt, lastAcceptedAt: reply.observedAt,
                expiryEvidence: reply.expiry)
            let plan = try OwnerMutationPlan(id: planID, owner: .accounts, operation: input.operation,
                scope: input.scope.scope, generations: input.scope.generations, deadline: input.deadline,
                mutations: [.upsert(.account(prepared.account)), .upsert(.session(session))] + mutations)
            let revision = try successor(prepared.binding.selected?.ownerRevision, input: input)
            let published = try await accounts.commitAuthenticatedSession(plan, expectedRevision: prepared.binding.expectedRevision,
                proposed: ConfigurationGenerationOwnerState(scope: input.scope.scope,
                    generations: input.scope.generations, ownerRevision: revision), scope: input.scope) {
                    try check(input)
                    return session
                }
            guard published.ownerCommit?.batchID == planID, published.intent.mutationOperation == input.operation,
                  published.intent.proposed.scope == input.scope.scope,
                  published.intent.proposed.generations == input.scope.generations else {
                throw failure(.unknownOutcome, input)
            }
            return prepared.snapshot
        } catch {
            // An unconfirmed write can still own the candidate. Keep it protected for
            // M03/M17 reconciliation; never revoke a possibly committed token here.
            throw await publicationFailure(error, input: input)
        }
    }

    private func binding(for input: LoginInput) async throws -> Binding {
        try check(input)
        let session = try sessionGeneration(input)
        let scope = input.scope
        guard scope.scope.deviceID == nil, scope.scope.appID == nil, scope.scope.sourceID == nil,
              scope.generations.device == nil, scope.generations.pairing == nil else {
            throw failure(.invalidInput, input)
        }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard checkpoint.state.pending == nil else { throw failure(.unavailable, input) }
        let selected = checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts }?.intent.proposed
        if let prior = selected, prior.scope.accountID != nil {
            // Account switching and team selection use their own authorizations and drain.
            guard prior.scope == scope.scope,
                  session.rawValue > (prior.generations.session?.rawValue ?? 0) else {
                throw failure(.staleGeneration, input)
            }
        }
        let row = try await store.accountSelectionRow(scope.accountID, at: checkpoint)
        let expected = try await store.revision(for: scope.scope, generations: scope.generations)
        let after = try await store.configurationGenerationCheckpoint()
        try check(input)
        guard checkpoint.storeRevision == after.storeRevision, checkpoint.state == after.state else {
            throw failure(.staleGeneration, input)
        }
        return Binding(expectedRevision: expected, selected: selected, prior: row?.record)
    }

    private func validate(_ reply: Reply, provider: ProviderScope, prior: AccountRecord?, input: LoginInput) throws {
        guard reply.operation == input.operation, reply.scope == input.scope, reply.provider == provider,
              reply.token.id != input.password.id, reply.token.deadline.instant <= input.deadline.instant else {
            throw failure(.staleGeneration, input)
        }
        guard reply.identity.realmID == realm, prior.map({ $0.verifiedIdentity?.claim == reply.identity }) ?? true else {
            throw failure(.userRejected, input)
        }
        let now = wallTime()
        guard reply.observedAt.timeIntervalSince1970.isFinite, reply.observedAt <= now else {
            throw failure(.invalidInput, input)
        }
        if case .known(let expiry) = reply.expiry {
            guard expiry.timeIntervalSince1970.isFinite, expiry > now else { throw failure(.deadlineExceeded, input) }
        }
        let tokenScope = try Scope(installationID: input.scope.installationID, accountID: input.scope.accountID)
        let generations = ContextGenerations(account: input.scope.generations.account, session: input.scope.generations.session)
        try reply.token.validate(issuer: .accounts, consumer: .accounts, purpose: .accountCredential,
            operation: input.operation, scope: tokenScope, generations: generations, at: clock.now())
    }

    private func account(_ reply: Reply, prior: AccountRecord?, memberships: [TeamMembershipSnapshot],
                         input: LoginInput) throws -> AccountRecord {
        guard memberships.count <= OwnerMutationPlan.maximumMutations - 2,
              memberships.allSatisfy({ $0.reference.accountTeam.accountID == input.scope.accountID }),
              Set(memberships.map(\.reference.membershipID)).count == memberships.count,
              Set(memberships.map(\.reference.accountTeam)).count == memberships.count,
              let generation = input.scope.generations.account else {
            throw failure(.invalidInput, input)
        }
        let membership = memberships.first { $0.reference.accountTeam.appleTeamID == input.scope.teamID }
        guard input.scope.teamID == nil || membership != nil else { throw failure(.staleGeneration, input) }
        return try AccountRecord(reference: AccountReference(accountID: input.scope.accountID,
            revision: AccountRecordRevision(rawValue: successor(prior?.reference.revision.rawValue, input: input)),
            generation: generation), installationID: input.scope.installationID, emailLocator: input.emailLocator,
            displayName: reply.displayName, verifiedIdentity: VerifiedAppleAccountIdentity(claim: reply.identity),
            status: .verified, selectedMembership: membership?.reference,
            credentialReference: prior?.reference.generation == generation ? prior?.credentialReference : nil)
    }

    private func membershipMutations(_ memberships: [TeamMembershipSnapshot], for input: LoginInput) async throws
    -> [OwnerStoreMutation] {
        var mutations: [OwnerStoreMutation] = []
        for membership in memberships {
            try check(input)
            let key = StoreRecordKey.teamMembership(membership.reference.membershipID)
            let previous = try await store.readHistorical(owner: .accounts, key: key,
                scope: input.scope.scope, generations: input.scope.generations)
            if previous?.historicalRecord != .teamMembership(membership) {
                mutations.append(.upsert(.teamMembership(membership)))
            }
        }
        return mutations
    }

    private func requireCurrent(_ provider: ProviderScope, binding expected: Binding, input: LoginInput) async throws {
        try check(input)
        guard try await currentProvider(input) == provider,
              try await binding(for: input) == expected else { throw failure(.staleGeneration, input) }
        try check(input)
    }

    private func sessionGeneration(_ input: LoginInput) throws -> SessionGeneration {
        guard let generation = input.scope.generations.session else { throw failure(.invalidInput, input) }
        return generation
    }

    private func successor(_ revision: UInt64?, input: LoginInput) throws -> UInt64 {
        let (next, overflow) = (revision ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw failure(.unavailable, input) }
        return next
    }

    private func publicationFailure(_ error: any Error, input: LoginInput) async -> Failure {
        guard let problem = error as? Failure else { return failure(.unknownOutcome, input) }
        if problem.effectCertainty == .unknown || problem.effectCertainty == .partial { return problem }
        // Querying an uncertain writer is delegated to the existing owner. This read
        // does not replay the operation or recreate a live session.
        let recorded = try? await store.accountGenerationReceipt(input.operation)
        if recorded?.ownerCommit != nil { return failure(.unknownOutcome, input) }
        // Vault staging is still a recorded protection effect. Do not retry the
        // publication or ask the caller to remove a protected candidate.
        return Failure(classification: .init(domain: problem.domain, code: problem.code, phase: problem.phase,
            retry: .afterReconciliation, effectCertainty: .partial, recoveryAction: .reconcileEffect),
            operationID: input.operation.operationID, attemptID: input.operation.attemptID,
            scope: input.scope.scope, backendCode: problem.backendCode)
    }

    private func check(_ input: LoginInput) throws {
        if Task.isCancelled { throw failure(.cancelled, input) }
        if input.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, input) }
    }

    private func failure(_ code: FailureCode, _ input: LoginInput) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: .authentication, code: code,
            phase: uncertain ? .committing : .validating, retry: uncertain ? .afterReconciliation : .newAttempt,
            effectCertainty: uncertain ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .startNewAttempt),
            operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope.scope)
    }
}
