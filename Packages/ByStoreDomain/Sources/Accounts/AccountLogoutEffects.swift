import Foundation

/// Local publication and retained credential evidence from the original M03 writer.
/// These references remain protected until their owner establishes separate cleanup.
public struct AccountUnselectionReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: AccountLogoutRequest
    public let selectionRevision: UInt64
    public let accountGeneration: AccountGeneration
    public let sessionGeneration: SessionGeneration?
    public let retainedCredentials: [SecretRef]
    public let credentialCoverageComplete: Bool
    public let storeRevision: UInt64

    public init(
        request: AccountLogoutRequest, selectionRevision: UInt64, accountGeneration: AccountGeneration,
        sessionGeneration: SessionGeneration?, retainedCredentials: [SecretRef], credentialCoverageComplete: Bool,
        storeRevision: UInt64
    ) throws {
        let context = request.context
        let (nextSelection, overflow) = context.selectionRevision.addingReportingOverflow(1)
        guard !overflow, selectionRevision == nextSelection, storeRevision > 0,
              accountGeneration == (try context.account.generation.successor()),
              sessionGeneration == (try context.scope.generations.session?.successor()),
              retainedCredentials.count <= 2, Set(retainedCredentials).count == retainedCredentials.count else {
            throw Self.stale(context)
        }
        let scope = try Scope(installationID: context.scope.installationID, accountID: context.account.accountID)
        for reference in retainedCredentials {
            guard reference.generations.session == nil || reference.generations.session == context.scope.generations.session else {
                throw Self.stale(context)
            }
            try reference.validate(owner: .accounts, purpose: .accountCredential, scope: scope,
                                   generations: ContextGenerations(account: context.account.generation,
                                                                  session: reference.generations.session),
                                   protectionClass: .accountCredential)
        }
        self.request = request
        self.selectionRevision = selectionRevision
        self.accountGeneration = accountGeneration
        self.sessionGeneration = sessionGeneration
        self.retainedCredentials = retainedCredentials
        self.credentialCoverageComplete = credentialCoverageComplete
        self.storeRevision = storeRevision
    }

    public var description: String { "AccountUnselectionReceipt(<redacted>)" }
    public var debugDescription: String { description }

    private static func stale(_ context: AccountLogoutContext) -> Failure {
        Failure(classification: FailureClassification(domain: .authentication, code: .staleGeneration,
            phase: .observing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope.scope)
    }
}

/// The dependent owners close admission for the original scope through the M03 save.
public protocol AccountLogoutDrainPort: Sendable {
    func withDrainedAccountJobs<Result: Sendable>(
        _ context: AccountLogoutContext, _ commit: @Sendable () async throws -> Result
    ) async throws -> Result
}

public enum AccountLogoutLocalState: Hashable, Sendable {
    case notStarted
    case committed(AccountUnselectionReceipt)
    case unresolved
}

public protocol AccountLogoutSelectionPort: Sendable {
    func commitLogoutSelection(
        _ request: AccountLogoutRequest, decisions: any DecisionPort, jobs: any AccountLogoutDrainPort
    ) async throws -> AccountUnselectionReceipt
    /// Reads the original operation and settles only its existing M17 selection attempt.
    func reconcileLogoutSelection(_ request: AccountLogoutRequest) async throws -> AccountLogoutLocalState
}

public enum AccountLogoutEffect: CaseIterable, Hashable, Sendable {
    case credentials, signingIdentities, providerState, anisetteHeaders, sideSignHeaders

    public func choice(in retention: LogoutRetention) -> ScopedMaterialRetention {
        switch self {
        case .credentials: .remove
        case .signingIdentities: retention.signingIdentities
        case .providerState: retention.providerState
        case .anisetteHeaders: retention.anisetteHeaders
        case .sideSignHeaders: retention.sideSignHeaders
        }
    }
}

/// The authority that owns an effect confirms either exact retained state or exact removal.
public struct AccountLogoutEffectReadback: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let selection: AccountUnselectionReceipt
    public let effect: AccountLogoutEffect
    public let confirmed: ScopedMaterialRetention

    public init(selection: AccountUnselectionReceipt, effect: AccountLogoutEffect, confirmed: ScopedMaterialRetention) {
        self.selection = selection
        self.effect = effect
        self.confirmed = confirmed
    }

    public var description: String { "AccountLogoutEffectReadback(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol AccountLogoutEffectPort: Sendable {
    /// The original owner reserves this effect against the exact selection receipt before dispatch.
    /// It revalidates the original target after suspension, protects replacement state, and
    /// closes any borrowers before retiring their protected references.
    func applyLogoutEffect(_ effect: AccountLogoutEffect, after selection: AccountUnselectionReceipt) async throws
    /// Observation of the exact attempt. This entry point may never dispatch or retry a mutation.
    func readLogoutEffect(
        _ effect: AccountLogoutEffect, after selection: AccountUnselectionReceipt
    ) async throws -> AccountLogoutEffectReadback?
}
