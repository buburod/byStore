import ByStoreDomain
import Foundation

/// One M04 list observation per installation. The M02 reader owns saved state; the only
/// retained fetch result here is the last candidate for presentation. Reads do not fetch.
public actor AnisetteRegistryObservation {
    private static let maximumObservers = 32
    public nonisolated let installationID: InstallationID
    private let configuration: any ConfigurationPort
    private let reader: (any ProviderListReader)?
    private let clock: any MonotonicClock
    private let scope: SettingScope
    private let descriptors: SettingDescriptorRegistry

    private var saved: ConfigSnapshot?
    private var observation: ProviderRegistryObservation?
    private var latestRefresh: UUID?
    private var observers: [UUID: AsyncStream<ProviderRegistryObservation>.Continuation] = [:]
    private var pendingObservers: Set<UUID> = []
    private var upstreamTask: Task<Void, Never>?
    private var upstreamToken: UUID?
    private var upstreamStartingToken: UUID?
    private var upstreamStartWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        installationID: InstallationID, configuration: any ConfigurationPort,
        reader: (any ProviderListReader)?, clock: any MonotonicClock
    ) throws {
        self.installationID = installationID
        self.configuration = configuration
        self.reader = reader
        self.clock = clock
        scope = try SettingScope(identity: Scope(installationID: installationID))
        descriptors = try ProviderSettings.configurationRegistry()
    }

    public func observe() async throws -> AsyncStream<ProviderRegistryObservation> {
        guard observers.count + pendingObservers.count < Self.maximumObservers else {
            throw AnisettePreparationFailure.make(.unavailable)
        }
        let id = UUID()
        let stream = AsyncStream<ProviderRegistryObservation>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pendingObservers.insert(id)
        do {
            let token = try await ensureM02Observation()
            _ = try await readSaved()
            guard upstreamToken == token, upstreamTask != nil else {
                throw AnisettePreparationFailure.make(.unavailable)
            }
            guard let observation else { throw AnisettePreparationFailure.make(.unavailable) }
            pendingObservers.remove(id)
            observers[id] = stream.continuation
            stream.continuation.onTermination = { [weak self] _ in
                Task { await self?.detach(id) }
            }
            stream.continuation.yield(observation)
            return stream.stream
        } catch {
            pendingObservers.remove(id)
            detach(id)
            throw error
        }
    }

    public func refresh(expected: ConfigSnapshotID, deadline: MonotonicDeadline) async throws -> ProviderRegistryObservation {
        try check(deadline)
        let base = try await readSaved()
        try check(deadline)
        guard saved == base, base.id == expected, let observation, let rows = base.providerRegistry else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        guard observation.refresh != .offline, let reader else { return observation }
        guard let text = try anisetteSetting("SET-010", in: base, descriptors: descriptors)?.stringValue else {
            throw AnisettePreparationFailure.make(.unavailable)
        }
        let endpoint = try ProviderRegistryEndpoint(text)
        let token = UUID()
        latestRefresh = token
        publish(base: base.id, rows: rows, phase: .refreshing)

        do {
            let bytes = try await reader.readList(at: endpoint, deadline: deadline)
            try await ensureCurrentRefresh(token, base: base, deadline: deadline)
            let candidate = try ProviderSettings.importRegistryJSON(bytes, existing: rows)
            return publish(
                base: base.id, rows: rows, phase: .refreshed,
                lastGood: ProviderListCandidate(registryID: base.id, rows: candidate.snapshot)
            )
        } catch {
            guard latestRefresh == token else { throw AnisettePreparationFailure.make(.staleGeneration) }
            if Task.isCancelled || error is CancellationError || (error as? Failure)?.code == .cancelled {
                if saved == base { publish(base: base.id, rows: rows, phase: .idle) }
                throw AnisettePreparationFailure.make(.cancelled)
            }
            // A failed read must also check that this candidate still belongs to the current
            // M02 snapshot. A newer configuration or offline choice supersedes the refresh.
            let current: ConfigSnapshot
            do {
                current = try await readSaved()
            } catch {
                guard latestRefresh == token, saved == base else {
                    throw AnisettePreparationFailure.make(.staleGeneration)
                }
                let failure = AnisettePreparationFailure.normalize(error, phase: .observing)
                if failure.code == .cancelled {
                    publish(base: base.id, rows: rows, phase: .idle)
                    throw failure
                }
                return publish(base: base.id, rows: rows, phase: .failed(failure))
            }
            guard current == base, saved == base, latestRefresh == token else {
                throw AnisettePreparationFailure.make(.staleGeneration)
            }
            let failure = deadline.isExpired(at: clock.now())
                ? AnisettePreparationFailure.make(.deadlineExceeded)
                : AnisettePreparationFailure.normalize(error, phase: .observing)
            return publish(base: base.id, rows: rows, phase: .failed(failure))
        }
    }

    /// Also used by provider admission. The retained observation never serves as authority.
    func readSaved() async throws -> ConfigSnapshot {
        try AnisettePreparationFailure.checkCancellation()
        let current = try await readSnapshot(scope)
        guard let rows = current.providerRegistry,
              let offline = try anisetteSetting("SET-103", in: current, descriptors: descriptors)?.booleanValue else {
            throw AnisettePreparationFailure.make(.integrityFailure)
        }
        try install(current, rows: rows, offline: offline)
        return current
    }

    /// Settings and registry reads share the same injected M02 authority.
    func readSnapshot(_ requested: SettingScope) async throws -> ConfigSnapshot {
        try AnisettePreparationFailure.checkCancellation()
        guard requested.identity.installationID == installationID else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
        do {
            let current = try await configuration.snapshot(requested)
            try AnisettePreparationFailure.checkCancellation()
            guard current.scope == requested, current.schemaVersion == SettingSchema.v1Version else {
                throw AnisettePreparationFailure.make(.integrityFailure)
            }
            return current
        } catch {
            throw AnisettePreparationFailure.normalize(error, phase: .observing)
        }
    }

    private func ensureCurrentRefresh(_ token: UUID, base: ConfigSnapshot, deadline: MonotonicDeadline) async throws {
        try check(deadline)
        let current = try await readSaved()
        try check(deadline)
        guard latestRefresh == token, current == base, saved == base else {
            throw AnisettePreparationFailure.make(.staleGeneration)
        }
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        try AnisettePreparationFailure.checkCancellation()
        guard !deadline.isExpired(at: clock.now()) else { throw AnisettePreparationFailure.make(.deadlineExceeded) }
    }

    @discardableResult
    private func publish(
        base: ConfigSnapshotID, rows: ProviderRegistrySnapshot, phase: ProviderListRefreshState,
        lastGood: ProviderListCandidate? = nil
    ) -> ProviderRegistryObservation {
        let next = ProviderRegistryObservation(
            savedID: base, savedRows: rows, refresh: phase, lastGood: lastGood ?? observation?.lastGood
        )
        observation = next
        for observer in observers.values { observer.yield(next) }
        return next
    }

    private func ensureM02Observation() async throws -> UUID {
        if upstreamTask != nil {
            guard let upstreamToken else { throw AnisettePreparationFailure.make(.unavailable) }
            return upstreamToken
        }
        if upstreamStartingToken != nil {
            await withCheckedContinuation { upstreamStartWaiters.append($0) }
            if upstreamTask != nil, let upstreamToken { return upstreamToken }
            throw AnisettePreparationFailure.make(.unavailable)
        }

        let token = UUID()
        upstreamStartingToken = token
        upstreamToken = token
        do {
            let source = try await configuration.observeSnapshots(scope)
            guard upstreamStartingToken == token, !observers.isEmpty || !pendingObservers.isEmpty else {
                throw AnisettePreparationFailure.make(.cancelled)
            }
            upstreamStartingToken = nil
            upstreamTask = Task { [weak self] in
                await self?.consume(source, token: token)
            }
            resumeUpstreamStartWaiters()
            return token
        } catch {
            let failure = AnisettePreparationFailure.normalize(error, phase: .observing)
            guard upstreamStartingToken == token else { throw failure }
            upstreamStartingToken = nil
            upstreamToken = nil
            resumeUpstreamStartWaiters()
            throw failure
        }
    }

    private func consume(_ source: AsyncThrowingStream<ConfigSnapshot, Error>, token: UUID) async {
        do {
            for try await snapshot in source {
                guard token == upstreamToken, !Task.isCancelled else { break }
                accept(snapshot, token: token)
            }
            if token == upstreamToken, !Task.isCancelled {
                failObservation(AnisettePreparationFailure.make(.unavailable), token: token)
            }
        } catch {
            if token == upstreamToken, !Task.isCancelled {
                failObservation(AnisettePreparationFailure.normalize(error, phase: .observing), token: token)
            }
        }
        if token == upstreamToken {
            upstreamToken = nil
            upstreamTask = nil
        }
    }

    private func accept(_ current: ConfigSnapshot, token: UUID) {
        guard token == upstreamToken else { return }
        do {
            guard current.scope == scope, current.schemaVersion == SettingSchema.v1Version,
                  let rows = current.providerRegistry,
                  let offline = try anisetteSetting("SET-103", in: current, descriptors: descriptors)?.booleanValue else {
                throw AnisettePreparationFailure.make(.integrityFailure)
            }
            try install(current, rows: rows, offline: offline)
        } catch {
            failObservation(AnisettePreparationFailure.normalize(error, phase: .observing), token: token)
        }
    }

    private func install(_ current: ConfigSnapshot, rows: ProviderRegistrySnapshot, offline: Bool) throws {
        if let saved {
            guard current.revision.rawValue >= saved.revision.rawValue else {
                throw AnisettePreparationFailure.make(.staleGeneration)
            }
            if current.revision == saved.revision, current != saved {
                throw AnisettePreparationFailure.make(.integrityFailure)
            }
        }
        guard current != saved else {
            if let observation, case .failed = observation.refresh {
                publish(
                    base: current.id,
                    rows: rows,
                    phase: offline ? .offline : (reader == nil ? .unavailable : .idle)
                )
            }
            return
        }
        saved = current
        // A saved revision change supersedes any refresh based on the previous registry. It
        // does not change runtime availability or promote a fetched candidate to saved state.
        latestRefresh = nil
        publish(base: current.id, rows: rows, phase: offline ? .offline : (reader == nil ? .unavailable : .idle))
    }

    private func failObservation(_ failure: Failure, token: UUID) {
        guard token == upstreamToken else { return }
        if let observation {
            publish(base: observation.savedID, rows: observation.savedRows, phase: .failed(failure))
        }
        let terminated = observers.values
        observers.removeAll()
        for continuation in terminated { continuation.finish() }
        upstreamToken = nil
        upstreamTask?.cancel()
        upstreamTask = nil
        resumeUpstreamStartWaiters()
    }

    private func resumeUpstreamStartWaiters() {
        let waiters = upstreamStartWaiters
        upstreamStartWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func detach(_ id: UUID) {
        pendingObservers.remove(id)
        observers.removeValue(forKey: id)
        guard observers.isEmpty, pendingObservers.isEmpty else { return }
        upstreamStartingToken = nil
        upstreamToken = nil
        upstreamTask?.cancel()
        upstreamTask = nil
        resumeUpstreamStartWaiters()
    }

    deinit {
        upstreamTask?.cancel()
        for observer in observers.values { observer.finish() }
    }
}

func anisetteSetting(
    _ rawID: String, in snapshot: ConfigSnapshot, descriptors: SettingDescriptorRegistry
) throws -> SettingValue? {
    let id = try SettingID(rawID)
    guard let descriptor = descriptors.descriptor(for: id), descriptor.scopes.contains(snapshot.scope.kind) else {
        throw AnisettePreparationFailure.make(.integrityFailure)
    }
    if let row = snapshot.setting(id) { return row.value }
    if case .value(let value) = descriptor.definition.defaultValue { return value }
    return nil
}
