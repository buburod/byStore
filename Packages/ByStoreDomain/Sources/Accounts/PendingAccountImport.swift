import Foundation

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
        guard scope.installationID == destination.installationID,
              scope.accountID == destination.accountID,
              scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
              destination.scope.deviceID == nil, destination.scope.appID == nil, destination.scope.sourceID == nil,
              generations.account == destination.generations.account,
              generations.device == nil, generations.pairing == nil,
              destination.generations.device == nil, destination.generations.pairing == nil,
              revision > 0, candidateRevision.rawValue > 0 else { return false }
        if let team = scope.teamID {
            return team == destination.teamID && generations.team == destination.generations.team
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
