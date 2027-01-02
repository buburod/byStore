import ByStoreDomain
import Foundation

/// M14 coordinates a single optional Shortcuts window around deferred M11
/// installs. M11 retains the leases, journal, effect lane and per-app outcomes.
public actor CellularRefreshChoreography {
    public enum Route: Sendable { case wifi, cellularLocalDevVPN, cellularWireGuard, proxy, unavailable }

    /// The host supplies fresh route and setting evidence from the relevant
    /// authorities. An absent path or an openURL callback cannot provide it.
    public struct Reading: Sendable, CustomDebugStringConvertible {
        public enum Origin: Sendable, Equatable {
            case stable, unsettled, user
            /// Independently observed and settled for this exact transition.
            case shortcut(OperationIdentity)
        }
        let work: BackgroundWorkReference
        let route: Route
        let generation: ScopeGeneration
        let state: CellularConnectivityState?
        let origin: Origin
        let configuration: M14BackgroundConfiguration
        let shortcuts: Set<M14ShortcutName>
        let deviceReady: Bool
        let authorized: Bool

        public init(work: BackgroundWorkReference, route: Route, generation: ScopeGeneration,
                    state: CellularConnectivityState?, origin: Origin, configuration: M14BackgroundConfiguration,
                    shortcuts: Set<M14ShortcutName>, deviceReady: Bool, authorized: Bool) {
            self.work = work
            self.route = route
            self.generation = generation
            self.state = state
            self.origin = origin
            self.configuration = configuration
            self.shortcuts = shortcuts
            self.deviceReady = deviceReady
            self.authorized = authorized
        }

        fileprivate func belongs(to ref: BackgroundWorkReference) -> Bool {
            work == ref && configuration.scope.identity.installationID == ref.scope.installationID && authorized
        }

        fileprivate func canTurnOff(_ plan: CellularRestorationPlan) -> Bool {
            belongs(to: plan.work) && route == .cellularLocalDevVPN && generation == plan.routeGeneration
                && state == .enabled && origin == .stable && shortcuts.isSuperset(of: [plan.off, plan.on])
                && configuration.isCellularRefreshEnabled && configuration.revision == plan.configurationRevision
                && configuration.turnOffDataShortcutName == plan.off && configuration.turnOnDataShortcutName == plan.on
                && configuration.turnOffDataBaseDelayOverride == plan.offDelay
                && configuration.turnOnDataBaseDelayOverride == plan.onDelay
        }

        fileprivate func ownsOff(_ plan: CellularRestorationPlan) -> Bool {
            belongs(to: plan.work) && route == .cellularLocalDevVPN && generation == plan.routeGeneration
                && state == .disabled && origin == .shortcut(plan.work.identity)
        }

        public var debugDescription: String { "CellularRefresh.Reading(<redacted>)" }
    }

    public struct Job: Sendable {
        let work: BackgroundWorkReference
        let revision: EventSequence
        let configuration: ConfigurationRevision
        let deadline: MonotonicDeadline
        let prepare: @Sendable () async throws -> ProfileOnlyRenewal.Deferred

        public init(owner: ProfileOnlyRenewal, request: ProfileOnlyRenewal.Request) throws {
            let state = request.journal
            let identity = OperationIdentity(operationID: state.operationID, attemptID: state.attemptID,
                parentOperationID: state.plan.parentOperationID, requestID: state.plan.requestID)
            work = try .init(identity: identity, kind: .profileRefresh, scope: state.scope, generations: state.generations)
            revision = state.revision
            configuration = state.plan.context.configurationRevision
            deadline = request.plan.selection.deadline
            prepare = { try await owner.deferInstallation(request) }
        }
    }

    public enum Restoration: Sendable, Equatable {
        case notRequired, restored
        /// Keep P18 active and surface a request for fresh authority or user intervention.
        case pendingUserAction
    }

    public struct Outcome: Sendable, CustomDebugStringConvertible {
        public fileprivate(set) var applications: [OperationID: ProfileOnlyRenewal.Result] = [:]
        public fileprivate(set) var failure: Failure?
        public fileprivate(set) var off: CellularShortcutLaunch?
        public fileprivate(set) var restoration: Restoration = .notRequired
        public var debugDescription: String { "CellularRefresh.Outcome(<redacted>)" }
    }

    public typealias Observe = @MainActor @Sendable (BackgroundWorkReference) -> Reading?
    public typealias Sleep = @Sendable (UInt64) async throws -> Void
    private let store: any CellularRestorationStore
    private let shortcuts: any CellularShortcutClient
    private let observe: Observe
    private let clock: any MonotonicClock
    private let sleep: Sleep
    private var coordinating = false

    public init(store: any CellularRestorationStore, shortcuts: any CellularShortcutClient,
                observe: @escaping Observe, clock: any MonotonicClock,
                sleep: @escaping Sleep = { try await Task.sleep(nanoseconds: $0) }) {
        self.store = store
        self.shortcuts = shortcuts
        self.observe = observe
        self.clock = clock
        self.sleep = sleep
    }

    public func refresh(_ jobs: [Job], deadline: MonotonicDeadline) async -> Outcome {
        var result = Outcome()
        let deadline = MonotonicDeadline(instant: jobs.reduce(deadline.instant) { min($0, $1.deadline.instant) })
        var batches: [(Job, ProfileOnlyRenewal.Deferred, Reading)] = []
        var reserved: CellularRestorationPlan?
        var ownsWindow = false
        defer { if ownsWindow { coordinating = false } }
        do {
            try check(deadline)
            guard let first = jobs.first, jobs.count <= BackgroundRefreshSelection.maximumCandidates,
                  Set(jobs.map(\.work.operationID)).count == jobs.count,
                  Set(jobs.map(\.work.requestID)).count == jobs.count,
                  Set(jobs.map(\.work.scope.appID)).count == jobs.count,
                  jobs.allSatisfy({ $0.work.scope.installationID == first.work.scope.installationID
                      && $0.work.scope.deviceID == first.work.scope.deviceID
                      && $0.work.generations.device == first.work.generations.device
                      && $0.work.generations.pairing == first.work.generations.pairing
                      && $0.configuration == first.configuration }) else { throw problem(.invalidInput) }
            let initial = try await reading(first)
            let wifi = initial.route == .wifi
            var selected: CellularRestorationPlan?
            if !wifi {
                guard !coordinating else { throw problem(.conflictingIdentity) }
                coordinating = true
                ownsWindow = true
                guard initial.route == .cellularLocalDevVPN, initial.configuration.isCellularRefreshEnabled,
                      initial.origin == .stable, let original = initial.state else { throw problem(.unavailable) }
                guard try await store.pendingCellularRestoration() == nil else {
                    result.restoration = .pendingUserAction
                    throw problem(.conflictingIdentity)
                }
                if original == .enabled {
                    let plan = try CellularRestorationPlan(work: first.work, originalState: original,
                        operationRevision: first.revision, routeGeneration: initial.generation, configuration: initial.configuration)
                    guard initial.canTurnOff(plan) else { throw problem(.unavailable) }
                    selected = plan
                }
            }
            for job in jobs {
                try check(deadline)
                let current = try await reading(job)
                guard current.route == initial.route, current.generation == initial.generation,
                      wifi || (current.state == initial.state && current.origin == .stable
                               && current.configuration == initial.configuration) else { throw problem(.staleGeneration) }
                try check(deadline)
                let prepared = try await job.prepare()
                batches.append((job, prepared, current))
                guard prepared.ready else { throw problem(.unavailable) }
            }
            if let plan = selected {
                try check(deadline)
                guard await observe(first.work)?.canTurnOff(plan) == true else { throw problem(.staleGeneration) }
                result.restoration = .pendingUserAction
                try await store.commitCellularRestoration(.reserve(plan), deadline: deadline)
                reserved = plan
                let held = try await verified(plan, phase: .reserved)
                let fenced = try await advance(held, to: .offRequested, deadline: deadline)
                try check(deadline)
                let launch = await shortcuts.launch(plan.off, deadline: deadline) { [observe] in
                    observe(plan.work)?.canTurnOff(plan) == true
                }
                result.off = launch
                guard launch == .acknowledged else {
                    throw problem(launch == .unknown ? .unknownOutcome : .unavailable)
                }
                let acknowledged = try await advance(fenced, to: .offAcknowledged, deadline: deadline)
                try await delay(plan.offDelay, deadline)
                try await awaitDevice(plan, deadline)
                _ = try await advance(acknowledged, to: .offObserved, deadline: deadline)
            }
        } catch {
            result.failure = normalized(error)
        }

        // Even a rejected batch returns every prepared lease through M11.
        // Confirmed results remain independent of other apps and of cleanup.
        for (job, batch, original) in batches {
            let refusal = result.failure
            let active = reserved
            do {
                let value = try await batch.resume { [self] in
                    if let refusal { throw refusal }
                    try await requireInstallation(job, original: original, plan: active, deadline: deadline)
                }
                result.applications[job.work.operationID] = value
                if case .recoveryRequired(let recovery) = value, result.failure == nil { result.failure = recovery.primary }
            } catch { result.failure = result.failure ?? normalized(error) }
        }
        if let plan = reserved {
            let noHandoff = result.off == nil || result.off == .notSubmitted
            // Parent cancellation must not cancel the attempt to restore. The
            // same execution deadline and current permission still apply.
            result.restoration = await Task {
                await self.restore(plan, notSubmitted: noHandoff, deadline: deadline)
            }.value
        }
        return result
    }

    /// Called by startup and foreground with a fresh budget. This entry point
    /// cannot replay off, submit a profile, or reopen a completed operation.
    public func reconcile(deadline: MonotonicDeadline) async -> Restoration {
        guard !coordinating else { return .pendingUserAction }
        coordinating = true
        defer { coordinating = false }
        do {
            try check(deadline)
            guard let current = try await store.pendingCellularRestoration() else { return .notRequired }
            return await restore(current.plan, notSubmitted: false, deadline: deadline)
        } catch { return .pendingUserAction }
    }

    private func restore(_ plan: CellularRestorationPlan, notSubmitted: Bool,
                         deadline: MonotonicDeadline) async -> Restoration {
        do {
            try check(deadline)
            guard var row = try await store.pendingCellularRestoration(), row.plan == plan else { return .pendingUserAction }
            if row.phase == .reserved || (row.phase == .offRequested && notSubmitted) {
                try await store.commitCellularRestoration(.finish(row, .notSubmitted), deadline: deadline)
                return .notRequired
            }
            let intent = try plan.intent(deadline: deadline)
            guard let view = await observe(plan.work), view.belongs(to: plan.work),
                  view.generation == plan.routeGeneration else { return .pendingUserAction }
            if view.ownsOff(plan) {
                if row.phase == .offRequested || row.phase == .offAcknowledged {
                    row = try await advance(row, to: .offObserved, deadline: deadline)
                }
                guard row.phase == .offObserved, view.shortcuts.contains(plan.on) else { return .pendingUserAction }
                row = try await advance(row, to: .onRequested, deadline: deadline)
                let reply = await shortcuts.launch(plan.on, deadline: deadline) { [observe] in
                    guard let latest = observe(plan.work) else { return false }
                    return latest.ownsOff(plan) && latest.shortcuts.contains(plan.on)
                }
                if reply == .acknowledged {
                    row = try await advance(row, to: .onAcknowledged, deadline: deadline)
                }
                try await delay(plan.onDelay, deadline)
            }
            try check(deadline)
            guard let latest = await observe(plan.work), latest.belongs(to: plan.work),
                  latest.generation == plan.routeGeneration, latest.state == intent.originalState,
                  latest.origin == .shortcut(intent.operation) || latest.origin == .user else { return .pendingUserAction }
            try await store.commitCellularRestoration(.finish(row, .observedOriginal), deadline: deadline)
            return .restored
        } catch { return .pendingUserAction }
    }

    private func verified(_ plan: CellularRestorationPlan, phase: CellularRestorationRecord.Phase) async throws
        -> CellularRestorationRecord {
        guard let row = try await store.pendingCellularRestoration(), row.plan == plan, row.phase == phase else {
            throw problem(.unknownOutcome)
        }
        return row
    }

    private func advance(_ row: CellularRestorationRecord, to phase: CellularRestorationRecord.Phase,
                         deadline: MonotonicDeadline) async throws -> CellularRestorationRecord {
        try check(deadline)
        try await store.commitCellularRestoration(.advance(row, phase), deadline: deadline)
        return try await verified(row.plan, phase: phase)
    }

    private func reading(_ job: Job) async throws -> Reading {
        guard let value = await observe(job.work), value.belongs(to: job.work),
              value.configuration.revision == job.configuration else { throw problem(.staleGeneration) }
        try check(job.deadline)
        return value
    }

    private func requireInstallation(_ job: Job, original: Reading, plan: CellularRestorationPlan?,
                                     deadline: MonotonicDeadline) async throws {
        if let plan { _ = try await verified(plan, phase: .offObserved) }
        let view = try await reading(job)
        try check(deadline)
        guard view.generation == original.generation, view.route == original.route else {
            throw problem(.staleGeneration)
        }
        guard view.deviceReady else { throw problem(.unavailable) }
        if let plan {
            guard view.state == .disabled, view.origin == .shortcut(plan.work.identity) else {
                throw problem(.staleGeneration)
            }
        } else {
            guard view.route == .wifi || (view.route == .cellularLocalDevVPN && view.state == .disabled
                && view.origin == .stable && view.configuration.isCellularRefreshEnabled) else { throw problem(.unavailable) }
        }
    }

    private func awaitDevice(_ plan: CellularRestorationPlan, _ deadline: MonotonicDeadline) async throws {
        for attempt in 0...10 {
            try check(deadline)
            guard let view = await observe(plan.work), view.belongs(to: plan.work), view.generation == plan.routeGeneration,
                  view.route == .cellularLocalDevVPN, view.origin != .user else { throw problem(.staleGeneration) }
            if view.ownsOff(plan) && view.deviceReady { return }
            if attempt < 10 { try await pause(200_000_000, deadline) }
        }
        throw problem(.unknownOutcome)
    }

    private func delay(_ seconds: Double?, _ deadline: MonotonicDeadline) async throws {
        let duration = seconds ?? M14Settings.defaultCellularShortcutDelaySeconds
        try await pause(UInt64(duration * 1_000_000_000), deadline)
    }

    private func pause(_ nanoseconds: UInt64, _ deadline: MonotonicDeadline) async throws {
        let now = clock.now()
        guard now < deadline.instant, nanoseconds < deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds else {
            throw problem(.deadlineExceeded)
        }
        if nanoseconds > 0 { try await sleep(nanoseconds) }
        try check(deadline)
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw problem(.cancelled) }
        if deadline.isExpired(at: clock.now()) { throw problem(.deadlineExceeded) }
    }

    private func normalized(_ error: Error) -> Failure {
        error as? Failure ?? problem(error is CancellationError ? .cancelled : .backendFailure)
    }

    private func problem(_ code: FailureCode) -> Failure {
        .init(classification: .init(domain: code == .cancelled ? .cancellation : .system, code: code,
            phase: .observing, retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .unknownOutcome ? .unknown : .unavailable,
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none))
    }
}
