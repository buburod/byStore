import Foundation

/// Owner material present in the authenticated transfer envelope.
@_spi(AccountTransfer)
public struct AccountTransferContents: Hashable, Codable, Sendable {
    public let includesProviderState: Bool
    public let includesSigningIdentity: Bool
    public let includesCredential: Bool

    public init(includesProviderState: Bool, includesSigningIdentity: Bool, includesCredential: Bool = false) {
        self.includesProviderState = includesProviderState
        self.includesSigningIdentity = includesSigningIdentity
        self.includesCredential = includesCredential
    }
}

@_spi(AccountTransfer)
public enum AccountTransferFormat: String, Codable, Sendable {
    case bstxV1
    case legacySideconf
}

@_spi(AccountTransfer)
public struct AccountImportDecision: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Subject: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case artifact(SHA256Digest, retainedUntil: Date)
        case destination(VerifiedAppleAccountIdentity, AccountTeamScope)

        public var description: String { "AccountImportDecision.Subject(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let request: DecisionRequest
    public let subject: Subject

    public init(request: DecisionRequest, subject: Subject) {
        self.request = request
        self.subject = subject
    }

    public var description: String { "AccountImportDecision(<redacted>)" }
    public var debugDescription: String { description }
}

/// A durable readback of the M12 owner's current stage. Credentials and authorization
/// are supplied individually to the owner and are outside this status value.
@_spi(AccountTransfer)
public struct AccountTransferStatus: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Phase: String, Hashable, Sendable {
        case preparing, pending, cancelled, published
    }

    public let reference: PendingAccountImportReference
    public let phase: Phase

    public init(reference: PendingAccountImportReference, phase: Phase) {
        self.reference = reference
        self.phase = phase
    }

    public var description: String { "AccountTransferStatus(\(phase.rawValue), <redacted>)" }
    public var debugDescription: String { description }
}

/// Existing M03/M04/M06 admission and M17 pending journal behind the M12 workflow.
@_spi(AccountTransfer)
public protocol AccountTransferLifecyclePort: Sendable {
    func stage(
        _ input: ProtectedTransferInput, format: AccountTransferFormat,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus
    func publish(
        _ pending: PendingAccountImportReference, credential: SecretInput?, deadline: MonotonicDeadline,
        authenticationDecisions: any DecisionPort,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus
    func reconcileStage(_ input: ProtectedTransferInput, deadline: MonotonicDeadline) async throws -> AccountTransferStatus?
    func reconcilePublication(_ pending: PendingAccountImportReference, deadline: MonotonicDeadline) async throws -> AccountTransferStatus?
    func cancel(_ pending: PendingAccountImportReference, deadline: MonotonicDeadline) async throws -> AccountTransferStatus
}

/// A protected import's durable correlation. Its fields describe a stored candidate
/// but convey no credential access, session authority or permission to publish.
public struct PendingAccountImportReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let transferID: UUID
    public let candidateID: AccountTransferCandidateID
    public let candidateRevision: TransferCandidateRevision
    public let operation: OperationIdentity
    public let digest: SHA256Digest
    public let scope: Scope
    public let generations: ContextGenerations
    public let revision: UInt64

    public init(
        transferID: UUID, candidateID: AccountTransferCandidateID, candidateRevision: TransferCandidateRevision,
        operation: OperationIdentity, digest: SHA256Digest, scope: Scope, generations: ContextGenerations,
        revision: UInt64
    ) {
        self.transferID = transferID
        self.candidateID = candidateID
        self.candidateRevision = candidateRevision
        self.operation = operation
        self.digest = digest
        self.scope = scope
        self.generations = generations
        self.revision = revision
    }

    /// The authenticated scope may add a team to an account-only candidate. A team
    /// already bound by the approved input cannot be replaced during authentication.
    public func matchesDestination(_ destination: AccountTeamScope) -> Bool {
        matchesDestination(scope: destination.scope, generations: destination.generations)
    }

    @_spi(AccountTransfer)
    public func matchesDestination(scope destination: Scope, generations durable: ContextGenerations) -> Bool {
        guard scope.installationID == destination.installationID, scope.accountID != nil,
              scope.accountID == destination.accountID, generations.account != nil,
              scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
              destination.deviceID == nil, destination.appID == nil, destination.sourceID == nil,
              generations.account == durable.account, (destination.teamID == nil) == (durable.team == nil),
              generations.device == nil, generations.pairing == nil,
              durable.device == nil, durable.pairing == nil,
              revision > 0, candidateRevision.rawValue > 0 else { return false }
        if let team = scope.teamID {
            return team == destination.teamID && generations.team == durable.team
        }
        return generations.team == nil
    }

    public var description: String { "PendingAccountImportReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// The legacy process input is retained for reading and testing the old writer contract.
/// A current writer requires the original durable candidate and a fresh M03 admission.
public enum AccountTransferPublicationSource: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case input(ProtectedTransferInput)
    case pending(PendingAccountImportReference, deadline: MonotonicDeadline)

    public var transferID: UUID {
        switch self {
        case .input(let input): input.id
        case .pending(let reference, _): reference.transferID
        }
    }

    public var operation: OperationIdentity {
        switch self {
        case .input(let input): input.operation
        case .pending(let reference, _): reference.operation
        }
    }

    public var scope: Scope {
        switch self {
        case .input(let input): input.scope
        case .pending(let reference, _): reference.scope
        }
    }

    public var generations: ContextGenerations {
        switch self {
        case .input(let input): input.generations
        case .pending(let reference, _): reference.generations
        }
    }

    public var pendingReference: PendingAccountImportReference? {
        guard case .pending(let reference, _) = self else { return nil }
        return reference
    }

    public var description: String { "AccountTransferPublicationSource(<redacted>)" }
    public var debugDescription: String { description }
}
