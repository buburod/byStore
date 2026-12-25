import ByStoreDomain

/// M04 activity is a separate installation-global owner record on the existing M17 writer.
public struct ProviderRegistryActivityRepository: ProviderRegistrySyncStore {
    private let store: PrivateStore
    private let schema: StoreSchema

    public init(store: PrivateStore, schema: StoreSchema) {
        self.store = store
        self.schema = schema
    }

    public func registrySyncSnapshot(installationID: InstallationID) async throws -> ProviderRegistrySyncSnapshot {
        try await open()
        return try await store.readRegistryActivity(installation: installationID, schema: schema)
    }

    public func persistRegistrySyncState(
        _ state: ProviderOwnerState, replacing previous: ProviderRegistrySyncSnapshot,
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ProviderRegistrySyncSnapshot {
        try await open()
        return try await store.writeRegistryActivity(state, previous: previous, operation: operation, schema: schema, deadline: deadline)
    }

    public func reconcileRegistrySyncState(
        _ state: ProviderOwnerState, replacing previous: ProviderRegistrySyncSnapshot,
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ProviderRegistrySyncReconciliation {
        try await open()
        return try await store.reconcileRegistryActivity(state, previous: previous, operation: operation, schema: schema, deadline: deadline)
    }

    private func open() async throws {
        switch try await store.open(schema) {
        case .ready: return
        case .unavailable(let failure), .corrupt(let failure), .locked(let failure): throw failure
        default:
            throw Failure(classification: .init(domain: .persistence, code: .unavailable, phase: .acquiring,
                                               retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead))
        }
    }
}
