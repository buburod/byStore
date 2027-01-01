import ByStoreDomain
import Foundation

/// Optional M11 follow-up. M01 supplies the installed-app launch facility; a launch
/// result never changes the already committed installation or retries its effects.
public actor AutomaticOpenAfterInstall {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let installation: FullInstallation.Request
        public let event: CommittedOperationEvent
        public let installed: AppInstalledStateSnapshot
        public let record: InstalledApplicationRecord
        public let configuration: M11GlobalConfiguration

        public init(installation: FullInstallation.Request, outcome: FullInstallation.Result) throws {
            guard case .installed(let event, let state, let resources, _) = outcome,
                  let terminal = event.terminalSnapshot, terminal.plan == installation.operation,
                  terminal.attemptID == installation.attempt, terminal.state == .succeeded,
                  terminal.effectCertainty == .confirmed, !terminal.hasUnresolvedEffects,
                  state.operationID == installation.identity.operationID,
                  state.scope == installation.selection.scope, state.generations == installation.selection.generations,
                  state.presence == .present, let record = state.currentRecord, record.activity == .active,
                  record.key == installation.target, record.scope == state.scope,
                  record.originalMainBundleID == installation.originalBundleID,
                  let configuration = resources.configuration,
                  configuration.scope.identity.installationID == state.scope.installationID,
                  configuration.revision == installation.selection.configurationRevision else {
                throw Failure(classification: .init(domain: .application, code: .unavailable, phase: .validating,
                    retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                    operationID: installation.identity.operationID, attemptID: installation.attempt,
                    scope: installation.selection.scope)
            }
            self.installation = installation
            self.event = event
            installed = state
            self.record = record
            self.configuration = configuration
        }
        public var debugDescription: String { "AutomaticOpenAfterInstall.Request(<redacted>)" }
    }

    public enum Skip: Hashable, Sendable { case disabled, byStore }
    public enum Result: Sendable, CustomDebugStringConvertible {
        case opened
        case skipped(Skip)
        case failed(Failure)
        public var debugDescription: String { "AutomaticOpenAfterInstall.Result(<redacted>)" }
    }

    /// The existing M17 publication and exact current slot, account/device generations
    /// and launch eligibility must be revalidated. Frozen next-plan preferences stay frozen.
    public typealias Current = @Sendable (Request) async throws -> InstalledApplicationRecord?
    /// The selected M01/OS facility resolves the generated installed-app URL or supported
    /// launch facility for this exact record. No arbitrary URL or shortcut grants authority.
    public typealias Open = @Sendable (Request) async throws -> Bool

    private let byStoreSlot: InstalledApplicationKey
    private let current: Current
    private let open: Open
    private let clock: any MonotonicClock
    private var consumed = false

    public init(byStoreSlot: InstalledApplicationKey, current: @escaping Current, open: @escaping Open,
                clock: any MonotonicClock) {
        self.byStoreSlot = byStoreSlot
        self.current = current
        self.open = open
        self.clock = clock
    }

    public func execute(_ request: Request) async -> Result {
        guard !consumed else { return .failed(failure(.unavailable, request)) }
        consumed = true
        var submitted = false
        do {
            try check(request)
            guard byStoreSlot.deviceID == request.record.key.deviceID else {
                throw failure(.staleGeneration, request)
            }
            guard request.configuration.isAutoLaunchAppAfterInstallEnabled else { return .skipped(.disabled) }
            guard request.record.key != byStoreSlot else { return .skipped(.byStore) }
            try await requireCurrent(request)
            submitted = true
            let opened = try await open(request)
            try check(request)
            try await requireCurrent(request)
            return opened ? .opened : .failed(failure(.unavailable, request, phase: .observing))
        } catch {
            let code: FailureCode = error is CancellationError ? .cancelled : .backendFailure
            let fallback = failure(code, request)
            let normalized = Failure.normalized(error, as: fallback.classification)
            let c = normalized.classification
            return .failed(Failure(classification: submitted
                ? .init(domain: c.domain, code: c.code, phase: c.phase, retry: .afterReconciliation,
                    effectCertainty: .unknown, recoveryAction: .reconcileEffect)
                : c, operationID: request.installation.identity.operationID,
                attemptID: request.installation.attempt, scope: request.installed.scope,
                backendCode: normalized.backendCode))
        }
    }

    private func requireCurrent(_ request: Request) async throws {
        try check(request)
        let record = try await current(request)
        try check(request)
        guard record == request.record else { throw failure(.staleGeneration, request) }
    }

    private func check(_ request: Request) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !request.installation.operation.deadline.isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, request)
        }
    }

    private func failure(_ code: FailureCode, _ request: Request, phase: FailurePhase = .validating) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .application, code: code,
            phase: phase, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: request.installation.identity.operationID,
            attemptID: request.installation.attempt, scope: request.installed.scope)
    }
}
