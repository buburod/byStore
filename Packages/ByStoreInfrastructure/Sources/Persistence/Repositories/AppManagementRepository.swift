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

struct AppRecoveryPublication: Sendable {
    let storeRevision: StoreRevision
    let registrations: [UUID]
    let plan: RecoveryPlan
    let authorization: RecoveryAuthorization
}

/// M11's local P08/P18 repository. The protected store remains the sole writer.
/// Reads return metadata and observations. They cannot restore a session or authorize an effect.
@_spi(PrivateStore)
public struct AppManagementRepository: AppRecoveryJournalPort, AppOperationProgressJournalPort, Sendable {
    private let store: PrivateStore
    private let schema: StoreSchema
    private let installationID: InstallationID
    private let generations: any ConfigurationGenerationFence
    private let clock: any MonotonicClock
    private let journal: OperationJournalStore
    private let outbox: CommittedEventOutbox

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
        let journal = OperationJournalStore(store: store, schema: schema)
        self.journal = journal
        outbox = CommittedEventOutbox(journal: journal)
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

    public func recoverySnapshot(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot {
        try await check(scope, generations, deadline: deadline, requiresInstalledSlot: false)
        let response = try await journal.journal(.read(id, scope: scope, generations: generations, after: .init(rawValue: 0)),
                                                 owner: .appManagement)
        try await check(scope, generations, deadline: deadline, requiresInstalledSlot: false)
        guard case .snapshot(let snapshot) = response.outcome else {
            throw AppManagementRepositoryFailure.make(.integrityFailure, scope: scope)
        }
        return snapshot
    }

    public func progressEvents(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, after: EventSequence,
        deadline: MonotonicDeadline
    ) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        _ = try await recoverySnapshot(id, scope: scope, generations: generations, deadline: deadline)
        let request = CommittedEventReplayRequest(operationID: id, owner: .appManagement, scope: scope,
                                                  generations: generations, after: after)
        return try await outbox.events(for: request, validateRegistration: {
            try await check(scope, generations, deadline: deadline, requiresInstalledSlot: false)
        }, validateDelivery: {
            try await check(scope, generations, deadline: nil, requiresInstalledSlot: false)
        })
    }

    public func commitCancellation(_ command: JournalCommand, deadline: MonotonicDeadline) async throws -> JournalReceipt {
        let scope: Scope
        let expected: ContextGenerations
        switch command {
        case .transition(let before, let event, _):
            switch event.payload {
            case .transition(to: .cancelling, evidence: .cancellationRequested):
                break
            case .transition(to: .recoveryRequired, evidence: .uncertainOutcome)
                where before.state == .cancelling && before.cancellationRequested:
                break
            default:
                throw AppManagementRepositoryFailure.make(.userRejected, scope: before.scope)
            }
            scope = before.scope
            expected = before.generations
        case .commitOutcome(let event, installedState: nil):
            guard let terminal = event.terminalSnapshot, terminal.state == .cancelled, terminal.cancellationRequested,
                  case .transition(to: .cancelled, let evidence) = event.event.payload else {
                throw AppManagementRepositoryFailure.make(.userRejected, scope: event.terminalSnapshot?.scope)
            }
            switch evidence {
            case .cancelledBeforeStart, .cancellationRequested, .cancelledWithoutExternalEffects, .callsDrained:
                break
            default:
                // A cancellation command cannot replace the separate recovery decision.
                throw AppManagementRepositoryFailure.make(.userRejected, scope: terminal.scope)
            }
            scope = terminal.scope
            expected = terminal.generations
        default:
            throw AppManagementRepositoryFailure.make(.invalidInput)
        }
        try await check(scope, expected, deadline: deadline, requiresInstalledSlot: false)
        let recovery = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
        return try await journal.journal(command, owner: .appManagement, recovery: recovery)
    }

    public func saveRecoveryProposal(_ plan: RecoveryPlan) async throws {
        try await check(plan.scope, plan.generations, deadline: plan.expiresAt, requiresInstalledSlot: false)
        let receipt = try await journal.journal(.saveRecoveryProposal(plan), owner: .appManagement,
                                                recovery: JournalRecoveryMetadata(operationResources: .unchanged))
        try requireStoredProposal(plan, receipt: receipt)
        try await check(plan.scope, plan.generations, deadline: plan.expiresAt, requiresInstalledSlot: false)
    }

    public func issueRecoveryAuthorization(
        _ plan: RecoveryPlan, request: DecisionRequest, answer: DecisionAnswer
    ) async throws -> RecoveryAuthorization {
        guard plan.owner == .appManagement, plan.action != .requireUserAction,
              request.id.rawValue == plan.id, request.deadline == plan.expiresAt,
              request.choices == [.approve, .reject] else {
            throw AppManagementRepositoryFailure.make(.userRejected, scope: plan.scope)
        }
        try checkDeadline(plan.expiresAt, scope: plan.scope)
        let chosen: DecisionChoice
        do {
            chosen = try request.validate(answer, in: DecisionValidationContext(operationID: plan.operationID,
                attemptID: plan.attemptID, generations: plan.generations), at: clock.now())
        } catch {
            throw AppManagementRepositoryFailure.make(.staleGeneration, scope: plan.scope)
        }
        guard chosen == .approve else { throw AppManagementRepositoryFailure.make(.userRejected, scope: plan.scope) }
        let authorization = try RecoveryAuthorization(id: UUID(), plan: plan, expiresAt: request.deadline, authorizedAt: clock.now())
        let publication = try await recoveryPublication(plan, authorization: authorization)
        let result = try await journal.commitAppRecovery(.saveRecoveryProposal(plan),
            recovery: JournalRecoveryMetadata(operationResources: .unchanged), publication: publication)
        try requireStoredProposal(plan, receipt: result)
        return authorization
    }

    public func commitRecovery(
        _ plan: RecoveryPlan, authorization: RecoveryAuthorization, before: OperationSnapshot
    ) async throws -> OperationHandle {
        let publication = try await recoveryPublication(plan, authorization: authorization)
        let event = try authorization.appRecoveryEvent(for: plan, snapshot: before,
            newAttemptID: .init(UUID()), at: clock.now())
        let after = try OperationReducer().reduce(before, event)
        let result = try await journal.commitAppRecovery(.transition(before: before, event: event, committedSnapshot: after),
            recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree),
            publication: publication)
        if case .unknown(let failure) = result.outcome { throw failure }
        guard case .transitioned(let committed) = result.outcome else {
            throw AppManagementRepositoryFailure.make(.integrityFailure, scope: plan.scope)
        }
        return OperationHandle(operationID: committed.operationID, cursor: committed.committedRevision)
    }

    private func recoveryPublication(_ plan: RecoveryPlan, authorization: RecoveryAuthorization) async throws -> AppRecoveryPublication {
        try await check(plan.scope, plan.generations, deadline: authorization.expiresAt, requiresInstalledSlot: false)
        let revision = try await store.recoveryStoreRevision(schema: schema)
        let publication = try await store.prepareAppRecoveryPublication(
            at: revision, plan: plan, authorization: authorization
        )
        try await check(plan.scope, plan.generations, deadline: authorization.expiresAt, requiresInstalledSlot: false)
        return publication
    }

    private func requireStoredProposal(_ plan: RecoveryPlan, receipt: JournalReceipt) throws {
        if case .unknown(let failure) = receipt.outcome { throw failure }
        guard case .recoveryStored(plan) = receipt.outcome else {
            throw AppManagementRepositoryFailure.make(.integrityFailure, scope: plan.scope)
        }
    }

    private func check(
        _ scope: Scope, _ expected: ContextGenerations, deadline: MonotonicDeadline?, requiresInstalledSlot: Bool = true
    ) async throws {
        try checkDeadline(deadline, scope: scope)
        guard scope.installationID == installationID, scope.deviceID != nil, expected.device != nil else {
            throw AppManagementRepositoryFailure.make(.invalidInput, scope: scope)
        }
        if requiresInstalledSlot {
            guard case .installed = scope.appID else { throw AppManagementRepositoryFailure.make(.invalidInput, scope: scope) }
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
