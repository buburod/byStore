import ByStoreDomain
import Foundation

/// M11 runs independently admitted app refreshes in expiry order, with self last.
public actor RefreshAllAndPartialResults {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let selection: SelectionContext
        public let applications: [ManualAppRefresh.Request]
        public let selfApplication: InstalledAppID?

        public init(selection: SelectionContext, applications: [ManualAppRefresh.Request], selfApplication: InstalledAppID?) throws {
            guard !applications.isEmpty, applications.count <= SelectionContext.maximumSelections,
                  selection.interactionPolicy == .foreground,
                  applications.count == selection.selectedApplications.count,
                  Set(applications.map { $0.installed.installedApplicationID }).count == applications.count,
                  Set(applications.map { $0.installed.key }).count == applications.count,
                  Set(applications.map { $0.plan.operationID }).count == applications.count,
                  Set(applications.map { $0.plan.operationPlan.requestID }).count == applications.count,
                  Set(applications.map { $0.plan.attemptID }).count == applications.count else {
                throw batchRefreshFailure(.invalidInput, scope: selection.scope)
            }
            let bindings = Set(applications.map {
                InstalledApplicationRevisionBinding(installedApplicationID: $0.installed.installedApplicationID,
                    key: $0.installed.key, revision: $0.installed.revision)
            })
            guard bindings == Set(selection.expectedInstalledRevisions),
                  Set(selection.selectedApplications) == Set(applications.map {
                      ApplicationSelection.installed(id: $0.installed.installedApplicationID, key: $0.installed.key,
                          revision: $0.installed.revision)
                  }),
                  applications.allSatisfy({ item in
                      let own = item.plan.selection
                      return own.scope.installationID == selection.scope.installationID
                          && own.scope.accountID == selection.scope.accountID && own.scope.teamID == selection.scope.teamID
                          && own.scope.deviceID == selection.scope.deviceID && own.scope.sourceID == selection.scope.sourceID
                          && own.configurationRevision == selection.configurationRevision
                          && own.generations == selection.generations && own.deadline == selection.deadline
                  }),
                  selfApplication.map({ id in applications.contains { $0.installed.installedApplicationID == id } }) ?? true else {
                throw batchRefreshFailure(.staleGeneration, scope: selection.scope)
            }
            self.selection = selection
            self.applications = applications.sorted { left, right in
                let l = left.installed, r = right.installed
                if (l.installedApplicationID == selfApplication) != (r.installedApplicationID == selfApplication) {
                    return l.installedApplicationID != selfApplication
                }
                if l.expiresAt != r.expiresAt {
                    guard let leftExpiry = l.expiresAt else { return false }
                    guard let rightExpiry = r.expiresAt else { return true }
                    return leftExpiry < rightExpiry
                }
                return l.installedApplicationID.rawValue.uuidString < r.installedApplicationID.rawValue.uuidString
            }
            self.selfApplication = selfApplication
        }

        public var debugDescription: String { "RefreshAllAndPartialResults.Request(<redacted>)" }
    }

    public enum Outcome: Sendable, CustomDebugStringConvertible {
        case completed(ManualAppRefresh.Result)
        case failed(Failure)
        case skipped(Failure)
        public var debugDescription: String { "RefreshAllAndPartialResults.Outcome(<redacted>)" }
    }

    public struct Item: Sendable, CustomDebugStringConvertible {
        public let application: InstalledApplicationRevisionBinding
        public let operation: OperationIdentity
        public let outcome: Outcome
        public var debugDescription: String { "RefreshAllAndPartialResults.Item(<redacted>)" }
    }

    public struct Result: Sendable, CustomDebugStringConvertible {
        public let items: [Item]
        public var isConfirmedSuccess: Bool {
            !items.isEmpty && items.allSatisfy { item in
                if case .completed(.renewed) = item.outcome { return true }
                return false
            }
        }
        public var debugDescription: String { "RefreshAllAndPartialResults.Result(count: \(items.count))" }
    }

    public typealias Execute = @Sendable (ManualAppRefresh.Request) async throws -> ManualAppRefresh.Result
    private let execute: Execute
    private let current: CertificateValidationBeforeRefresh.Current
    private let clock: any MonotonicClock
    private var started = false

    public init(current: @escaping CertificateValidationBeforeRefresh.Current, execute: @escaping Execute,
                clock: any MonotonicClock) {
        self.current = current
        self.execute = execute
        self.clock = clock
    }

    public func refresh(_ request: Request) async throws -> Result {
        guard !started else { throw batchRefreshFailure(.unavailable, scope: request.selection.scope) }
        started = true
        var results: [Item] = []
        for app in request.applications {
            let outcome: Outcome
            var dispatched = false
            do {
                try check(app)
                guard app.installed.activity == .active else {
                    throw batchRefreshFailure(.unavailable, scope: app.plan.selection.scope)
                }
                let selection = try await current(app.plan.identity)
                try check(app)
                guard selection == app.plan.selection else {
                    throw batchRefreshFailure(.staleGeneration, scope: app.plan.selection.scope)
                }
                dispatched = true
                let result = try await execute(app)
                try validate(result, for: app)
                outcome = .completed(result)
            } catch {
                let fallback = batchRefreshFailure(dispatched ? .unknownOutcome : .unavailable, scope: app.plan.selection.scope)
                let value = Failure.normalized(error, as: fallback.classification)
                let failure = Failure(classification: value.classification, operationID: app.plan.operationID,
                    attemptID: app.plan.attemptID, scope: app.plan.selection.scope, backendCode: value.backendCode)
                outcome = dispatched ? .failed(failure) : .skipped(failure)
            }
            results.append(Item(application: .init(installedApplicationID: app.installed.installedApplicationID,
                key: app.installed.key, revision: app.installed.revision), operation: app.plan.identity, outcome: outcome))
        }
        return Result(items: results)
    }

    private func check(_ input: ManualAppRefresh.Request) throws {
        try input.plan.validate(currentScope: input.plan.selection.scope,
            currentSelections: input.plan.selection.selectedApplications,
            currentConfigurationRevision: input.plan.selection.configurationRevision,
            currentGenerations: input.plan.selection.generations,
            currentInstalledRevisions: [input.installed.installedApplicationID: input.installed.revision],
            consumedDecisionIDs: [], at: clock.now())
    }

    private func validate(_ result: ManualAppRefresh.Result, for request: ManualAppRefresh.Request) throws {
        switch result {
        case .blocked:
            return
        case .recoveryRequired(let recovery, _):
            guard recovery.journal.plan == request.plan.operationPlan,
                  recovery.journal.attemptID == request.plan.attemptID else {
                throw batchRefreshFailure(.staleGeneration, scope: request.plan.selection.scope)
            }
        case .renewed(let event, let installed, let confirmed):
            guard let terminal = event.terminalSnapshot else {
                throw batchRefreshFailure(.integrityFailure, scope: request.plan.selection.scope)
            }
            let result = try AppOperationResult(plan: request.plan, operation: terminal, applications: [installed],
                effectReceipts: confirmed.map(\.receipt))
            guard result.isConfirmedSuccess, let record = installed.currentRecord,
                  record.installedApplicationID == request.installed.installedApplicationID,
                  record.revision > request.installed.revision,
                  record.signer == request.installed.signer,
                  confirmed.count == request.installed.extensions.count + 1,
                  Set(confirmed.map { $0.binding.target.path }).count == confirmed.count,
                  Set(confirmed.map { $0.binding }) == Set(record.profileBindings),
                  Set(confirmed.map { $0.receipt.effectID }) == terminal.completion?.observedEffectIDs,
                  confirmed.allSatisfy({ proof in
                      proof.binding.application == record.key && proof.receipt.certainty == .confirmed
                          && proof.observation.evidence.level == .independentlyObserved
                          && proof.observation.evidence.expectedDigest == proof.binding.profileID.digest
                          && proof.observation.evidence.actualDigest == proof.binding.profileID.digest
                  }) else {
                throw batchRefreshFailure(.integrityFailure, scope: request.plan.selection.scope)
            }
        }
    }
}

private func batchRefreshFailure(_ code: FailureCode, scope: Scope) -> Failure {
    let uncertain = code == .unknownOutcome
    return Failure(classification: .init(domain: .application, code: code, phase: .observing,
        retry: uncertain ? .afterReconciliation : .never, effectCertainty: uncertain ? .unknown : .unavailable,
        recoveryAction: uncertain ? .reconcileEffect : .none), scope: scope)
}
