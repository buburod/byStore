import ByStoreDomain

/// M12's read-only diagnosis for the pre-iOS 13.5 profile paths.
public struct LegacyDeactivationActivation: Sendable {
    public enum HistoricalBehavior: String, Hashable, Sendable {
        case removeProfilesAndMarkInactive
        case refreshProfiles
    }

    /// The current owner values for the requested slot. A candidate represents
    /// an independently selected modern backup request, before plan admission.
    public struct Current: Sendable, CustomDebugStringConvertible {
        public let selection: SelectionContext
        public let installed: InstalledApplicationRecord
        public let device: M12DeviceOwnerState
        public let backupCandidate: BackupRequest?

        public init(selection: SelectionContext, installed: InstalledApplicationRecord,
                    device: M12DeviceOwnerState, backupCandidate: BackupRequest? = nil) {
            self.selection = selection
            self.installed = installed
            self.device = device
            self.backupCandidate = backupCandidate
        }

        public var debugDescription: String { "LegacyDeactivationActivation.Current(<redacted>)" }
    }

    public struct Unavailability: Hashable, Sendable, CustomDebugStringConvertible {
        public let requestedKind: BackupOperationKind
        public let historicalBehavior: HistoricalBehavior
        public let sourceWouldSelectLegacy: Bool
        /// Presentation may offer a separate request through BackupsPort.
        /// Consent, planning, and runtime qualification belong to that route.
        public let backupRoute: BackupOperationKind?
        public let failure: Failure

        public var debugDescription: String { "LegacyDeactivationActivation.Unavailability(\(requestedKind.rawValue))" }
    }

    public typealias ReadCurrent = @Sendable (SelectionContext) async throws -> Current

    private let readCurrent: ReadCurrent
    private let clock: any MonotonicClock

    public init(readCurrent: @escaping ReadCurrent, clock: any MonotonicClock) {
        self.readCurrent = readCurrent
        self.clock = clock
    }

    /// Diagnose the historical branch using M12's derived OS fact. The result
    /// carries only an unavailable outcome, without an operation or plan.
    public func diagnose(_ kind: BackupOperationKind, selection: SelectionContext) async throws -> Unavailability {
        try checkBudget(selection)
        let behavior: HistoricalBehavior
        switch kind {
        case .deactivate: behavior = .removeProfilesAndMarkInactive
        case .activate, .restore: behavior = .refreshProfiles
        case .manual: throw Self.failure(.invalidInput, scope: selection.scope)
        }
        guard selection.selectedApplications.count == 1, selection.expectedInstalledRevisions.count == 1,
              let expected = selection.expectedInstalledRevisions.first,
              selection.selectedApplications.first?.installedIdentity != nil,
              selection.scope.appID == .installed(expected.key) else {
            throw Self.failure(.invalidInput, scope: selection.scope)
        }

        let current: Current
        do {
            current = try await readCurrent(selection)
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw Self.failure(.cancelled, scope: selection.scope)
            }
            let failure = Failure.normalized(error, as: Self.failure(.persistenceFailure, scope: selection.scope).classification)
            throw Failure(classification: failure.classification, scope: selection.scope, backendCode: failure.backendCode)
        }

        try checkBudget(selection)
        let installed = current.installed
        guard installed.scope == selection.scope, installed.key == expected.key,
              installed.installedApplicationID == expected.installedApplicationID,
              current.device.scope.installationID == selection.scope.installationID,
              current.device.scope.deviceID == expected.key.deviceID else {
            throw Self.failure(.staleGeneration, scope: selection.scope)
        }
        try selection.validate(currentScope: current.selection.scope, currentSelections: current.selection.selectedApplications,
            currentConfigurationRevision: current.selection.configurationRevision, currentGenerations: current.selection.generations,
            currentInstalledRevisions: [installed.installedApplicationID: installed.revision], at: clock.now())

        let backupRoute: BackupOperationKind?
        if current.device.operatingSystemVersion.major >= 15,
           installed.evidence.level == .independentlyObserved || installed.evidence.level == .cryptographicallyVerified,
           let candidate = current.backupCandidate, candidate.kind == kind, candidate.target == installed,
           candidate.originalPayload.id == installed.artifactID {
            backupRoute = kind
        } else {
            backupRoute = nil
        }
        try checkBudget(selection)
        return Unavailability(requestedKind: kind, historicalBehavior: behavior,
            sourceWouldSelectLegacy: current.device.isLegacyDeactivationSupported, backupRoute: backupRoute,
            failure: Self.failure(.unavailable, scope: selection.scope))
    }

    private func checkBudget(_ selection: SelectionContext) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: selection.scope) }
        guard !selection.deadline.isExpired(at: clock.now()) else {
            throw Self.failure(.deadlineExceeded, scope: selection.scope)
        }
    }

    private static func failure(_ code: FailureCode, scope: Scope) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        let readFailed = code == .persistenceFailure
        return Failure(classification: .init(domain: cancelled ? .cancellation : (readFailed ? .persistence : .application),
            code: code, phase: .validating, retry: readFailed ? .safeRead : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: readFailed ? .retrySafeRead : .none),
            scope: scope)
    }
}
