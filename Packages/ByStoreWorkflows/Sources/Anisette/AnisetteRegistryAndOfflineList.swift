@_spi(ProviderRegistryTransfer) import ByStoreDomain
import Foundation

public enum ProviderRegistrySyncTrigger: Equatable, Sendable {
    case manual
    case daily
    case providerFailure
}

public enum ProviderRegistrySyncDisposition: Hashable, Sendable {
    case observed(ProviderRegistryObservation)
    case offline(ProviderRegistryObservation)
    case notDue
    case inFlight
}

/// Reuses M02's saved observation and M04's candidate reader. Refresh never publishes a
/// saved configuration, switches a provider or dispatches an authentication request.
public actor AnisetteRegistryAndOfflineList {
    private static let dailyInterval: TimeInterval = 24 * 60 * 60
    private static let failureInterval: TimeInterval = 15 * 60

    private let installationID: InstallationID
    private let configuration: any ConfigurationPort
    private let observation: AnisetteRegistryObservation
    private let activity: any ProviderRegistrySyncStore
    private let monotonic: any MonotonicClock
    private let wallClock: any ConfigurationWorkflowClock
    private let settings: SettingDescriptorRegistry
    private var refreshing = false
    private var lastGood: ProviderListCandidate?
    private struct UncertainActivity {
        let state: ProviderOwnerState
        let previous: ProviderRegistrySyncSnapshot
        let operation: OperationIdentity
        let failure: Failure
    }

    private var uncertainActivity: UncertainActivity?

    public init(
        installationID: InstallationID, configuration: any ConfigurationPort, listReader: any ProviderListReader,
        activity: any ProviderRegistrySyncStore, monotonic: any MonotonicClock, wallClock: any ConfigurationWorkflowClock
    ) throws {
        self.installationID = installationID
        self.configuration = configuration
        observation = try AnisetteRegistryObservation(
            installationID: installationID, configuration: configuration, reader: listReader, clock: monotonic
        )
        self.activity = activity
        self.monotonic = monotonic
        self.wallClock = wallClock
        settings = try ProviderSettings.configurationRegistry()
    }

    public func refresh(
        _ trigger: ProviderRegistrySyncTrigger, expected: ConfigSnapshotID,
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ProviderRegistrySyncDisposition {
        try check(deadline)
        if trigger != .manual, let uncertainActivity { throw uncertainActivity.failure }
        guard !refreshing else { return .inFlight }
        refreshing = true
        defer { refreshing = false }

        let saved = try await currentRegistry(expected: expected, deadline: deadline)
        guard let rows = saved.providerRegistry,
              let offline = try anisetteSetting("SET-103", in: saved, descriptors: settings)?.booleanValue else {
            throw AnisettePreparationFailure.make(.integrityFailure)
        }
        if offline {
            return .offline(ProviderRegistryObservation(savedID: saved.id, savedRows: rows,
                                                        refresh: .offline, lastGood: lastGood))
        }

        switch trigger {
        case .manual:
            return .observed(try await fetchCandidate(expected: expected, deadline: deadline))
        case .daily, .providerFailure:
            let previous = try await syncSnapshot(deadline: deadline)
            let now = wallClock.now()
            let seconds = now.timeIntervalSince1970
            let state = previous.state
            guard seconds.isFinite, seconds >= 0, state.lastDailySyncTimestamp <= seconds,
                  state.lastFailureSyncTimestamp <= seconds else {
                throw AnisettePreparationFailure.make(.staleGeneration)
            }
            if trigger == .providerFailure {
                guard seconds - state.lastFailureSyncTimestamp >= Self.failureInterval else { return .notDue }
                _ = try await currentRegistry(expected: expected, deadline: deadline)
                try await persist(ProviderOwnerState(importedFileName: state.importedFileName,
                    lastDailySyncTimestamp: state.lastDailySyncTimestamp, lastDailySyncSuccess: state.lastDailySyncSuccess,
                    lastFailureSyncTimestamp: seconds, now: now),
                    replacing: previous, operation: operation, deadline: deadline)
                return .observed(try await fetchCandidate(expected: expected, deadline: deadline))
            }
            guard !state.lastDailySyncSuccess || seconds - state.lastDailySyncTimestamp >= Self.dailyInterval else {
                return .notDue
            }

            let result = try await fetchCandidate(expected: expected, deadline: deadline)
            let succeeded: Bool
            switch result.refresh {
            case .refreshed: succeeded = true
            case .failed: succeeded = false
            default: return .observed(result)
            }
            try check(deadline)
            try await persist(ProviderOwnerState(importedFileName: state.importedFileName,
                lastDailySyncTimestamp: succeeded ? seconds : state.lastDailySyncTimestamp, lastDailySyncSuccess: succeeded,
                lastFailureSyncTimestamp: state.lastFailureSyncTimestamp, now: now),
                replacing: previous, operation: operation, deadline: deadline)
            return .observed(result)
        }
    }

    public func observeRegistry() async throws -> AsyncStream<ProviderRegistryObservation> {
        try await observation.observe()
    }

    /// Apply provider decisions against the same saved registry observed by the offline editor.
    public func preparation(
        owner: ProviderStateOwner, decisions: any DecisionPort, runtime: any AnisettePreparationRuntime
    ) throws -> AnisettePreparationWorkflow {
        try AnisettePreparationWorkflow(owner: owner, registry: observation, decisions: decisions,
                                        runtime: runtime, clock: monotonic)
    }

    public func reconcileActivity(deadline: MonotonicDeadline) async throws -> ProviderRegistrySyncReconciliation? {
        try check(deadline)
        guard let pending = uncertainActivity else { return nil }
        guard !refreshing else { return .unresolved }
        refreshing = true
        defer { refreshing = false }
        do {
            let result = try await activity.reconcileRegistrySyncState(
                pending.state, replacing: pending.previous, operation: pending.operation, deadline: deadline
            )
            switch result {
            case .unresolved:
                break
            case .notCommitted:
                uncertainActivity = nil
            case .committed(let snapshot):
                let (next, overflow) = pending.previous.revision.addingReportingOverflow(1)
                guard !overflow, snapshot.installationID == installationID,
                      snapshot.revision == next, snapshot.state == pending.state else {
                    throw AnisettePreparationFailure.make(.integrityFailure, phase: .observing)
                }
                uncertainActivity = nil
            }
            return result
        } catch {
            throw AnisettePreparationFailure.normalize(error, phase: .observing)
        }
    }

    /// Builds the existing M02 review plan for the exact current fetched candidate. An
    /// reviewed candidate can be saved only through the ordinary configuration writer.
    public func previewAdoption(
        _ candidate: ProviderListCandidate, context: FrozenContext, deadline: MonotonicDeadline
    ) async throws -> ChangePlan {
        try check(deadline)
        let saved = try await currentRegistry(expected: candidate.registryID, deadline: deadline)
        guard candidate == lastGood else { throw AnisettePreparationFailure.make(.staleGeneration) }
        let draft = try ConfigDraft(scope: saved.scope, baseSnapshotID: saved.id, context: context,
                                    changes: [], providerRegistry: candidate.rows)
        do {
            let plan = try await configuration.preview(draft, expectedRevision: saved.revision.rawValue)
            try check(deadline)
            guard lastGood == candidate, plan.scope == saved.scope, plan.baseSnapshotID == saved.id,
                  plan.validation.context == context, plan.providerRegistryCandidate == candidate.rows else {
                throw AnisettePreparationFailure.make(.staleGeneration)
            }
            return plan
        } catch {
            throw AnisettePreparationFailure.normalize(error, phase: .validating)
        }
    }

    public func previewFileImport(
        _ file: ArtifactRef, fileName: String, expected: ConfigSnapshotID,
        context: FrozenContext, operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ChangePlan {
        _ = try await currentRegistry(expected: expected, deadline: deadline)
        guard let importer = configuration as? any ProviderRegistryConfigurationImporting else {
            throw AnisettePreparationFailure.make(.unavailable)
        }
        let plan = try await importer.previewProviderRegistryFile(
            file, fileName: fileName, expected: expected, context: context, operation: operation, deadline: deadline
        )
        _ = try await currentRegistry(expected: expected, deadline: deadline)
        return plan
    }

    @_spi(ProviderRegistryTransfer) public func exportImportedRegistry(
        expected: ConfigSnapshotID, reader: any RetainedProviderRegistryReader, deadline: MonotonicDeadline
    ) async throws -> ProviderRegistryJSON {
        let (_, registry) = try await retainedRegistry(expected: expected, reader: reader, deadline: deadline)
        return try ProviderSettings.ordinaryRegistryExport(registry)
    }

    @_spi(ProviderRegistryTransfer) public func previewRestoreImportedRegistry(
        expected: ConfigSnapshotID, reader: any RetainedProviderRegistryReader,
        context: FrozenContext, deadline: MonotonicDeadline
    ) async throws -> ChangePlan {
        let (saved, registry) = try await retainedRegistry(expected: expected, reader: reader, deadline: deadline)
        let draft = try ConfigDraft(scope: saved.scope, baseSnapshotID: saved.id, context: context,
                                    changes: [], providerRegistry: registry)
        let plan = try await configuration.preview(draft, expectedRevision: saved.revision.rawValue)
        _ = try await currentRegistry(expected: expected, deadline: deadline)
        return plan
    }

    private func retainedRegistry(
        expected: ConfigSnapshotID, reader: any RetainedProviderRegistryReader, deadline: MonotonicDeadline
    ) async throws -> (ConfigSnapshot, ProviderRegistrySnapshot) {
        let saved = try await currentRegistry(expected: expected, deadline: deadline)
        guard try anisetteSetting("SET-103", in: saved, descriptors: settings)?.booleanValue == true,
              let originalOwner = configuration as? any ProviderRegistryConfigurationImporting,
              let original = try await originalOwner.selectedProviderRegistryFile(saved.scope),
              let existing = saved.providerRegistry else { throw AnisettePreparationFailure.make(.unavailable) }
        try check(deadline)
        let bytes = try await reader.readRetainedOriginal(original, deadline: deadline)
        _ = try await currentRegistry(expected: expected, deadline: deadline)
        let parsed = try ProviderSettings.importRegistryJSON(bytes, existing: existing)
        return (saved, parsed.snapshot)
    }

    public func exportRegistry(expected: ConfigSnapshotID, deadline: MonotonicDeadline) async throws -> ProviderRegistryJSON {
        let saved = try await currentRegistry(expected: expected, deadline: deadline)
        guard let registry = saved.providerRegistry else { throw AnisettePreparationFailure.make(.integrityFailure) }
        return try ProviderSettings.ordinaryRegistryExport(registry)
    }

    @_spi(ProviderRegistryTransfer) public func exportProtectedRegistry(
        expected: ConfigSnapshotID, context: FrozenContext, operation: OperationIdentity, protection: ExportProtection,
        transfer: any ProtectedProviderRegistryTransfer, deadline: MonotonicDeadline
    ) async throws -> ExportLease {
        let saved = try await currentRegistry(expected: expected, deadline: deadline)
        guard operation.operationID == context.operationID, context.scope == saved.scope.identity,
              context.configurationRevision == saved.revision,
              protection.owner == .anisette, protection.purpose == .providerRegistryExport,
              protection.format == .providerRegistry, protection.mode == .encrypted,
              let registry = saved.providerRegistry else {
            throw AnisettePreparationFailure.make(.invalidInput)
        }
        try protection.validate(operation: operation, scope: context.scope, generations: context.generations, at: monotonic.now())
        let payload = try ProviderSettings.protectedRegistryExport(registry)
        return try await transfer.prepareRegistryExport(payload, snapshotID: saved.id, context: context, operation: operation, protection: protection, deadline: deadline)
    }

    private func fetchCandidate(
        expected: ConfigSnapshotID, deadline: MonotonicDeadline
    ) async throws -> ProviderRegistryObservation {
        let result = try await observation.refresh(expected: expected, deadline: deadline)
        if result.refresh == .refreshed, let candidate = result.lastGood, candidate.registryID == result.savedID {
            let merged = try Self.merge(saved: result.savedRows, fetched: candidate.rows)
            lastGood = ProviderListCandidate(registryID: candidate.registryID, rows: merged)
        }
        return ProviderRegistryObservation(savedID: result.savedID, savedRows: result.savedRows, refresh: result.refresh,
                                           lastGood: lastGood)
    }

    /// Keep surviving local UUIDs, order and visibility. Source names can refresh;
    /// removed endpoints are omitted from this candidate and new endpoints follow.
    static func merge(saved: ProviderRegistrySnapshot, fetched: ProviderRegistrySnapshot) throws -> ProviderRegistrySnapshot {
        var remaining = Dictionary(uniqueKeysWithValues: fetched.entries.map { ($0.endpoint, $0) })
        var rows: [ProviderRegistryEntry] = []
        rows.reserveCapacity(fetched.entries.count)
        for row in saved.entries {
            guard let update = remaining.removeValue(forKey: row.endpoint) else { continue }
            rows.append(try ProviderRegistryEntry(id: row.id, name: update.name,
                                                 endpoint: row.endpoint, isHidden: row.isHidden))
        }
        for row in fetched.entries where remaining[row.endpoint] != nil {
            rows.append(try ProviderRegistryEntry(id: row.id, name: row.name, endpoint: row.endpoint))
        }
        return try ProviderRegistrySnapshot(entries: rows)
    }

    private func currentRegistry(expected: ConfigSnapshotID, deadline: MonotonicDeadline) async throws -> ConfigSnapshot {
        let current = try await observation.readSaved()
        try check(deadline)
        guard current.id == expected else { throw AnisettePreparationFailure.make(.staleGeneration) }
        return current
    }

    private func syncSnapshot(deadline: MonotonicDeadline) async throws -> ProviderRegistrySyncSnapshot {
        do {
            let previous = try await activity.registrySyncSnapshot(installationID: installationID)
            try check(deadline)
            guard previous.installationID == installationID else {
                throw AnisettePreparationFailure.make(.staleGeneration)
            }
            return previous
        } catch {
            throw AnisettePreparationFailure.normalize(error, phase: .observing)
        }
    }

    private func persist(
        _ state: ProviderOwnerState, replacing previous: ProviderRegistrySyncSnapshot,
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws {
        let (next, overflow) = previous.revision.addingReportingOverflow(1)
        guard !overflow else { throw AnisettePreparationFailure.make(.invariantViolation) }
        try check(deadline)

        do {
            let result = try await activity.persistRegistrySyncState(
                state, replacing: previous, operation: operation, deadline: deadline
            )
            guard result.installationID == installationID, result.revision == next, result.state == state else {
                throw AnisettePreparationFailure.make(.unknownOutcome, phase: .committing, certainty: .unknown)
            }
        } catch {
            let failure = AnisettePreparationFailure.normalize(error, phase: .committing, certainty: .unknown)
            if AnisettePreparationFailure.needsReconciliation(failure) {
                uncertainActivity = UncertainActivity(state: state, previous: previous, operation: operation, failure: failure)
            }
            throw failure
        }
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        try AnisettePreparationFailure.checkCancellation()
        guard !deadline.isExpired(at: monotonic.now()) else {
            throw AnisettePreparationFailure.make(.deadlineExceeded)
        }
    }
}
