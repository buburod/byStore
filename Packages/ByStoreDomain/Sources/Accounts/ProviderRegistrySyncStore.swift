import Foundation

/// Installation-global M04 activity metadata. It has no registry write or activation authority.
public struct ProviderRegistrySyncSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let installationID: InstallationID
    public let revision: UInt64
    public let state: ProviderOwnerState

    public init(installationID: InstallationID, revision: UInt64, state: ProviderOwnerState) {
        self.installationID = installationID
        self.revision = revision
        self.state = state
    }

    public var description: String { "ProviderRegistrySyncSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProviderRegistrySyncReconciliation: Hashable, Sendable {
    case committed(ProviderRegistrySyncSnapshot)
    case notCommitted
    case unresolved
}

/// Only the M04 owner store can confirm an original write outcome. Observing matching
/// timestamps without an operation-bound record cannot prove that write committed.
public protocol ProviderRegistrySyncStore: Sendable {
    func registrySyncSnapshot(installationID: InstallationID) async throws -> ProviderRegistrySyncSnapshot

    func persistRegistrySyncState(
        _ state: ProviderOwnerState,
        replacing previous: ProviderRegistrySyncSnapshot,
        operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) async throws -> ProviderRegistrySyncSnapshot

    /// Read-only reconciliation of one original compare-and-swap. It never dispatches that write.
    func reconcileRegistrySyncState(
        _ state: ProviderOwnerState,
        replacing previous: ProviderRegistrySyncSnapshot,
        operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) async throws -> ProviderRegistrySyncReconciliation
}
