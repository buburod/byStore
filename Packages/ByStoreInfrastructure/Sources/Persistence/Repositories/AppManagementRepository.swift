@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// A proposed link to M08's existing protected record. M17 checks this exact incarnation
/// against M08's committed metadata and recovery binding in the terminal transaction.
@_spi(PrivateStore)
public struct InstalledArtifactHold: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let ownerKey: ArtifactOwnerNaturalKey
    public let artifactID: ArtifactID
    public let manifestID: ManifestID
    public let file: ProtectedFileReference

    public init(ownerKey: ArtifactOwnerNaturalKey, artifactID: ArtifactID, manifestID: ManifestID,
                file: ProtectedFileReference) {
        self.ownerKey = ownerKey
        self.artifactID = artifactID
        self.manifestID = manifestID
        self.file = file
    }

    public var description: String { "InstalledArtifactHold(<redacted>)" }
    public var debugDescription: String { description }
}

struct AppInstallationPublication: Sendable {
    let storeRevision: StoreRevision
    let registrations: [UUID]
    let holds: [InstalledArtifactHold]
}

/// M11's local P08/P18 repository. The protected store remains the sole writer.
/// Reads return metadata and observations. They cannot restore a session or authorize an effect.
@_spi(PrivateStore)
public struct AppManagementRepository: Sendable {
    private let store: PrivateStore
    private let schema: StoreSchema
    private let installationID: InstallationID
    private let generations: any ConfigurationGenerationFence
    private let clock: any MonotonicClock
    private let journal: OperationJournalStore

    public init(store: PrivateStore, schema: StoreSchema, installationID: InstallationID,
                generations: any ConfigurationGenerationFence,
                clock: any MonotonicClock = ProtectedFileSystemClock()) throws {
        guard schema.version >= PrivateStore.appManagementWriterSchemaVersion else {
            throw AppManagementRepositoryFailure.make(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.installationID = installationID
        self.generations = generations
        self.clock = clock
        journal = OperationJournalStore(store: store, schema: schema)
    }

    public func record(
        _ id: InstalledAppID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> InstalledApplicationRecord? {
        try await check(scope, generations, deadline: deadline)
        let revision = try await store.recoveryStoreRevision(schema: schema)
        let value = try await store.readHistorical(owner: .appManagement, key: .installedApplication(id),
                                                    scope: scope, generations: generations)
        try await check(scope, generations, deadline: deadline)
        guard try await store.recoveryStoreRevision(schema: schema) == revision else {
            throw AppManagementRepositoryFailure.make(.staleGeneration, scope: scope)
        }
        try checkDeadline(deadline, scope: scope)
        guard let value else { return nil }
        guard !value.quarantined, case .installedApplication(let installed) = value.historicalRecord else {
            throw AppManagementRepositoryFailure.make(.integrityFailure, scope: scope)
        }
        return installed
    }

    /// The caller is the M11 owner, before external dispatch. Always forward the exact journal
    /// command, including an inherited M12 lock capability when present.
    public func persist(_ command: JournalCommand, recovery: JournalRecoveryMetadata) async throws -> JournalReceipt {
        // Outcome admission below is the only route for an ENT-16 slot update.
        switch command {
        case .commitOutcome:
            throw AppManagementRepositoryFailure.make(.userRejected)
        case .admit(let plan, _), .admitBackupChild(let plan, _, _):
            try await check(plan.context.scope, plan.context.generations, deadline: plan.deadline)
        default:
            break
        }
        return try await journal.journal(command, owner: .appManagement, recovery: recovery)
    }

    /// Publishes an independently checked terminal observation through M17's existing
    /// journal/outbox transaction. An unknown receipt can be read back through the same command.
    public func commitOutcome(
        _ event: CommittedOperationEvent, installedState: AppInstalledStateSnapshot,
        holds: [InstalledArtifactHold], recovery: JournalRecoveryMetadata
    ) async throws -> JournalReceipt {
        guard let terminal = event.terminalSnapshot, event.owner == .appManagement,
              case .installed(let key) = terminal.scope.appID, key == installedState.key,
              holds.count <= 2 else {
            throw AppManagementRepositoryFailure.make(.invalidInput, scope: event.terminalSnapshot?.scope)
        }
        let command = JournalCommand.commitOutcome(event: event, installedState: installedState)
        try command.validate(owner: .appManagement, at: clock.now())
        let deadline = terminal.state == .succeeded ? terminal.plan.deadline : nil
        try await check(terminal.scope, terminal.generations, deadline: deadline)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let publication = try await store.prepareAppInstallationPublication(
            at: observed, scope: terminal.scope, generations: terminal.generations, holds: holds
        )
        try await check(terminal.scope, terminal.generations, deadline: deadline)
        return try await journal.commitAppInstallation(command, recovery: recovery, publication: publication)
    }

    /// Resolve an uncertain save by exact readback, including after the operation's original
    /// deadline. This never repeats a write or an installed effect.
    public func reconcileOutcome(
        _ event: CommittedOperationEvent, installedState: AppInstalledStateSnapshot, deadline: MonotonicDeadline
    ) async throws -> JournalReceipt? {
        guard let terminal = event.terminalSnapshot, event.owner == .appManagement else {
            throw AppManagementRepositoryFailure.make(.userRejected)
        }
        try await check(terminal.scope, terminal.generations, deadline: deadline)
        let revision = try await store.recoveryStoreRevision(schema: schema)
        let receipt = try await store.readAppInstallationOutcome(event, state: installedState, at: revision, schema: schema)
        try await check(terminal.scope, terminal.generations, deadline: deadline)
        guard try await store.recoveryStoreRevision(schema: schema) == revision else {
            throw AppManagementRepositoryFailure.make(.staleGeneration, scope: terminal.scope)
        }
        try checkDeadline(deadline, scope: terminal.scope)
        return receipt
    }

    private func check(_ scope: Scope, _ expected: ContextGenerations, deadline: MonotonicDeadline?) async throws {
        try checkDeadline(deadline, scope: scope)
        guard scope.installationID == installationID, case .installed = scope.appID else {
            throw AppManagementRepositoryFailure.make(.invalidInput, scope: scope)
        }
        _ = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope,
                              generations: expected, value: 0)
        let live = try await generations.currentGenerations(for: scope)
        try checkDeadline(deadline, scope: scope)
        guard live == expected else {
            throw AppManagementRepositoryFailure.make(.staleGeneration, scope: scope)
        }
    }

    private func checkDeadline(_ deadline: MonotonicDeadline?, scope: Scope) throws {
        if Task.isCancelled { throw AppManagementRepositoryFailure.make(.cancelled, scope: scope) }
        if deadline?.isExpired(at: clock.now()) == true {
            throw AppManagementRepositoryFailure.make(.deadlineExceeded, scope: scope)
        }
    }
}

enum AppManagementRepositoryFailure {
    static func make(_ code: FailureCode, scope: Scope? = nil, operation: OperationIdentity? = nil) -> Failure {
        Failure(classification: FailureClassification(domain: .application, code: code, phase: .committing,
                    retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
    }
}
