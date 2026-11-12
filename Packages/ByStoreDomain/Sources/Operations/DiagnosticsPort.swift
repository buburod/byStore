import Foundation

public enum DiagnosticRevisionTag: Sendable {}
public typealias DiagnosticRevision = Generation<DiagnosticRevisionTag>

private enum DiagnosticsContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .application,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity? = nil,
        context: FrozenContext? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID ?? context?.operationID,
            attemptID: operation?.attemptID,
            scope: context?.scope
        )
    }

    static func invalid(_ operation: OperationIdentity? = nil, _ context: FrozenContext? = nil) -> Failure {
        make(.invalidInput, operation: operation, context: context)
    }

    static func stale(_ operation: OperationIdentity? = nil, _ context: FrozenContext? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            context: context
        )
    }

    static func expired(_ operation: OperationIdentity? = nil, _ context: FrozenContext? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            context: context
        )
    }

    static func cancelled(_ operation: OperationIdentity? = nil, _ context: FrozenContext? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            context: context
        )
    }

    static func partial(_ operation: OperationIdentity, _ context: FrozenContext) -> Failure {
        make(
            .partialEffect,
            domain: .persistence,
            phase: .committing,
            certainty: .partial,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operation: operation,
            context: context
        )
    }

    static func unknown(_ operation: OperationIdentity, _ context: FrozenContext) -> Failure {
        make(
            .unknownOutcome,
            domain: .persistence,
            phase: .observing,
            certainty: .unknown,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operation: operation,
            context: context
        )
    }

    static func validate(
        operation: OperationIdentity,
        context: FrozenContext,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        wallClockNow: Date,
        monotonicNow: MonotonicInstant,
        requestDeadline: MonotonicDeadline
    ) throws {
        if Task.isCancelled {
            throw cancelled(operation, context)
        }
        guard operation.operationID == context.operationID else {
            throw invalid(operation, context)
        }
        guard context.scope == currentScope,
              context.generations == currentGenerations else {
            throw stale(operation, context)
        }
        guard !context.isExpired(at: wallClockNow),
              !requestDeadline.isExpired(at: monotonicNow) else {
            throw expired(operation, context)
        }
    }
}

/// Closed event categories. Diagnostic events intentionally have no free-form text or metadata map.
public enum SanitizedEventCategory: String, CaseIterable, Hashable, Sendable {
    case operation
    case health
    case maintenance
    case storage
}

public struct SanitizedEventCode: Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) throws {
        guard rawValue > 0 else {
            throw DiagnosticsContractFailure.invalid()
        }
        self.rawValue = rawValue
    }
}

/// Allowlisted, bounded event metadata: category, numeric code, internal correlation and time only.
public struct SanitizedEvent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let category: SanitizedEventCategory
    public let code: SanitizedEventCode
    public let correlation: OperationIdentity
    public let occurredAt: Date

    public init(
        category: SanitizedEventCategory,
        code: SanitizedEventCode,
        correlation: OperationIdentity,
        occurredAt: Date
    ) throws {
        guard occurredAt.timeIntervalSince1970.isFinite else {
            throw DiagnosticsContractFailure.invalid(correlation)
        }
        self.category = category
        self.code = code
        self.correlation = correlation
        self.occurredAt = occurredAt
    }

    public var description: String { "SanitizedEvent(<redacted>)" }
    public var debugDescription: String { description }
}

public enum HealthProbe: String, CaseIterable, Hashable, Sendable {
    case account
    case certificate
    case device
    case route
    case backend
    case storage
    case configuration
}

public enum HealthCondition: String, Hashable, Sendable {
    case satisfied
    case unsatisfied
}

public enum DiagnosticObservationOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case confirmed(HealthCondition, observation: Observation, validUntil: Date)
    case unavailable(Failure)
    case stale(Observation?, Failure)
    case partial(Failure)
    case unknown(Failure)

    public var description: String { "DiagnosticObservationOutcome(<redacted>)" }
    public var debugDescription: String { description }
}

/// One evidence-backed probe result. Free-form diagnostics never cross this boundary.
public struct DiagnosticObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let probe: HealthProbe
    public let outcome: DiagnosticObservationOutcome

    public init(probe: HealthProbe, outcome: DiagnosticObservationOutcome) throws {
        switch outcome {
        case .confirmed(_, let observation, let validUntil):
            guard Self.hasIndependentEvidence(observation.evidence),
                  observation.observedAt.timeIntervalSince1970.isFinite,
                  validUntil.timeIntervalSince1970.isFinite,
                  validUntil > observation.observedAt else {
                throw DiagnosticsContractFailure.invalid()
            }
        case .unavailable(let failure):
            guard failure.code == .unavailable,
                  failure.effectCertainty == .unavailable else {
                throw DiagnosticsContractFailure.invalid()
            }
        case .stale(let observation, let failure):
            guard failure.code == .staleGeneration else {
                throw DiagnosticsContractFailure.invalid()
            }
            if let observation {
                guard Self.hasIndependentEvidence(observation.evidence),
                      observation.observedAt.timeIntervalSince1970.isFinite else {
                    throw DiagnosticsContractFailure.invalid()
                }
            }
        case .partial(let failure):
            guard failure.code == .partialEffect,
                  failure.effectCertainty == .partial else {
                throw DiagnosticsContractFailure.invalid()
            }
        case .unknown(let failure):
            guard failure.code == .unknownOutcome,
                  failure.effectCertainty == .unknown,
                  failure.retry == .afterReconciliation,
                  failure.recoveryAction == .reconcileEffect else {
                throw DiagnosticsContractFailure.invalid()
            }
        }
        self.probe = probe
        self.outcome = outcome
    }

    fileprivate func validateIdentity(
        operation: OperationIdentity,
        context: FrozenContext
    ) throws {
        switch outcome {
        case .confirmed(_, let observation, _):
            guard observation.operationID == operation.operationID,
                  observation.scope == context.scope,
                  observation.generations == context.generations else {
                throw DiagnosticsContractFailure.stale(operation, context)
            }
        case .stale(let observation, let failure):
            try Self.validate(failure, operation: operation, context: context)
            if let observation,
               observation.operationID != operation.operationID
                    || observation.scope != context.scope
                    || observation.generations != context.generations {
                throw DiagnosticsContractFailure.stale(operation, context)
            }
        case .unavailable(let failure), .partial(let failure), .unknown(let failure):
            try Self.validate(failure, operation: operation, context: context)
        }
    }

    /// Evaluates freshness against the caller's wall-clock instant after identity is bound.
    public func validate(
        operation: OperationIdentity,
        context: FrozenContext,
        at wallClockNow: Date
    ) throws {
        try validateIdentity(operation: operation, context: context)
        switch outcome {
        case .confirmed(_, let observation, let validUntil):
            guard validUntil > wallClockNow,
                  observation.observedAt <= wallClockNow else {
                throw DiagnosticsContractFailure.stale(operation, context)
            }
        case .stale(let observation, _):
            if let observation, observation.observedAt > wallClockNow {
                throw DiagnosticsContractFailure.stale(operation, context)
            }
        case .unavailable, .partial, .unknown:
            break
        }
    }

    private static func validate(_ failure: Failure, operation: OperationIdentity, context: FrozenContext) throws {
        if let operationID = failure.operationID, operationID != operation.operationID {
            throw DiagnosticsContractFailure.stale(operation, context)
        }
        if let attemptID = failure.attemptID, attemptID != operation.attemptID {
            throw DiagnosticsContractFailure.stale(operation, context)
        }
        if let scope = failure.scope, scope != context.scope {
            throw DiagnosticsContractFailure.stale(operation, context)
        }
    }

    private static func hasIndependentEvidence(_ evidence: RedactedEvidence) -> Bool {
        evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified
    }

    public var description: String { "DiagnosticObservation(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded request for one frozen scope and a finite set of health probes.
public struct HealthScope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumProbes = HealthProbe.allCases.count

    public let operation: OperationIdentity
    public let context: FrozenContext
    public let probes: [HealthProbe]
    public let expectedRevision: DiagnosticRevision?
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        context: FrozenContext,
        probes: [HealthProbe],
        expectedRevision: DiagnosticRevision? = nil,
        deadline: MonotonicDeadline
    ) throws {
        guard operation.operationID == context.operationID,
              !probes.isEmpty,
              probes.count <= Self.maximumProbes,
              Set(probes).count == probes.count else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        if probes.contains(.account) && context.scope.accountID == nil {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        if probes.contains(.certificate) && (context.scope.accountID == nil || context.scope.teamID == nil) {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        if (probes.contains(.device) || probes.contains(.route) || probes.contains(.backend))
            && context.scope.deviceID == nil {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        self.operation = operation
        self.context = context
        self.probes = probes
        self.expectedRevision = expectedRevision
        self.deadline = deadline
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        wallClockNow: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        try DiagnosticsContractFailure.validate(
            operation: operation,
            context: context,
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            wallClockNow: wallClockNow,
            monotonicNow: monotonicNow,
            requestDeadline: deadline
        )
    }

    public var description: String { "HealthScope(<redacted>)" }
    public var debugDescription: String { description }
}

/// A scoped result collection. It deliberately has no aggregate healthy Boolean.
public struct HealthReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: HealthScope
    public let revision: DiagnosticRevision
    public let observations: [DiagnosticObservation]

    public init(
        request: HealthScope,
        revision: DiagnosticRevision,
        observations: [DiagnosticObservation]
    ) throws {
        guard request.expectedRevision == nil || request.expectedRevision == revision,
              observations.count == request.probes.count,
              Set(observations.map(\.probe)) == Set(request.probes) else {
            throw DiagnosticsContractFailure.stale(request.operation, request.context)
        }
        for observation in observations {
            try observation.validateIdentity(
                operation: request.operation,
                context: request.context
            )
        }
        self.request = request
        self.revision = revision
        self.observations = observations
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        wallClockNow: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        try request.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            wallClockNow: wallClockNow,
            monotonicNow: monotonicNow
        )
        if let expectedRevision = request.expectedRevision, revision != expectedRevision {
            throw DiagnosticsContractFailure.stale(request.operation, request.context)
        }
        for observation in observations {
            try observation.validate(
                operation: request.operation,
                context: request.context,
                at: wallClockNow
            )
        }
    }

    public var description: String { "HealthReport(<redacted>)" }
    public var debugDescription: String { description }
}

/// A request to export a bounded, sanitized revision through M17's one-use export lease.
public struct DiagnosticExport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumEntries = 1_000
    public static let maximumByteCount: UInt64 = 25 * 1_024 * 1_024

    public let operation: OperationIdentity
    public let context: FrozenContext
    public let revision: DiagnosticRevision
    public let categories: Set<SanitizedEventCategory>
    public let maximumEntries: Int
    public let maximumBytes: UInt64
    public let protection: ExportProtection
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        context: FrozenContext,
        revision: DiagnosticRevision,
        categories: Set<SanitizedEventCategory>,
        maximumEntries: Int,
        maximumBytes: UInt64,
        protection: ExportProtection,
        deadline: MonotonicDeadline
    ) throws {
        guard operation.operationID == context.operationID,
              !categories.isEmpty,
              (1...Self.maximumEntries).contains(maximumEntries),
              (1...Self.maximumByteCount).contains(maximumBytes),
              protection.owner == .diagnostics,
              protection.purpose == .diagnosticsExport,
              protection.format == .diagnosticsArchive,
              protection.mode == .sanitized,
              protection.explicitConsent else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        self.operation = operation
        self.context = context
        self.revision = revision
        self.categories = categories
        self.maximumEntries = maximumEntries
        self.maximumBytes = maximumBytes
        self.protection = protection
        self.deadline = deadline
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        wallClockNow: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        try DiagnosticsContractFailure.validate(
            operation: operation,
            context: context,
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            wallClockNow: wallClockNow,
            monotonicNow: monotonicNow,
            requestDeadline: deadline
        )
        try protection.validate(
            operation: operation,
            scope: context.scope,
            generations: context.generations,
            at: monotonicNow
        )
    }

    public func validate(
        lease: ExportLease,
        handoffID: UUID,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        wallClockNow: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        try validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            wallClockNow: wallClockNow,
            monotonicNow: monotonicNow
        )
        guard lease.deadline.instant <= deadline.instant else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        try lease.validate(
            owner: .diagnostics,
            protection: protection,
            handoffID: handoffID,
            operation: operation,
            scope: context.scope,
            generations: context.generations,
            at: monotonicNow
        )
    }

    public var description: String { "DiagnosticExport(<redacted>)" }
    public var debugDescription: String { description }
}

public struct MaintenanceActionID: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public var description: String { "MaintenanceActionID(<redacted>)" }
    public var debugDescription: String { description }
}

public enum MaintenanceAuthority: Hashable, Sendable {
    case diagnostics
    case protectedFiles(ProtectedValueOwner)
    case store(StoreOwner)
}

public struct SanitizedFileName: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumUTF8Count = 255
    public let value: String

    public init(_ value: String) throws {
        let count = value.utf8.count
        guard (1...Self.maximumUTF8Count).contains(count),
              value != ".",
              value != "..",
              !value.contains("/"),
              !value.contains("\\"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw DiagnosticsContractFailure.invalid()
        }
        self.value = value
    }

    public var description: String { "SanitizedFileName(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ExplorerEntryKind: String, Hashable, Sendable {
    case file
    case directory
}

public struct ExplorerQuery: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumEntries = 100

    public let operation: OperationIdentity
    public let context: FrozenContext
    public let owner: ProtectedValueOwner
    public let rootID: UUID
    public let parentID: UUID?
    public let cursor: UUID?
    public let maximumEntries: Int
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        context: FrozenContext,
        owner: ProtectedValueOwner,
        rootID: UUID,
        parentID: UUID? = nil,
        cursor: UUID? = nil,
        maximumEntries: Int,
        deadline: MonotonicDeadline
    ) throws {
        guard operation.operationID == context.operationID,
              (1...Self.maximumEntries).contains(maximumEntries) else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        self.operation = operation
        self.context = context
        self.owner = owner
        self.rootID = rootID
        self.parentID = parentID
        self.cursor = cursor
        self.maximumEntries = maximumEntries
        self.deadline = deadline
    }

    public func validate(
        capability: FileScope,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        wallClockNow: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        try DiagnosticsContractFailure.validate(
            operation: operation,
            context: context,
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            wallClockNow: wallClockNow,
            monotonicNow: monotonicNow,
            requestDeadline: deadline
        )
        guard capability.rootID == rootID, capability.owner == owner else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        try capability.validate(
            action: .enumerate,
            owner: owner,
            operation: operation,
            scope: context.scope,
            generations: context.generations,
            at: monotonicNow
        )
    }

    public func validate(_ entries: [ExplorerEntry]) throws {
        guard entries.count <= maximumEntries,
              Set(entries.map(\.reference.id)).count == entries.count else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        for entry in entries {
            try entry.validate(for: self)
        }
    }

    public var description: String { "ExplorerQuery(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ExplorerEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reference: ProtectedFileReference
    public let parentID: UUID?
    public let name: SanitizedFileName
    public let kind: ExplorerEntryKind

    public init(
        reference: ProtectedFileReference,
        parentID: UUID?,
        name: SanitizedFileName,
        kind: ExplorerEntryKind,
        for query: ExplorerQuery
    ) throws {
        self.reference = reference
        self.parentID = parentID
        self.name = name
        self.kind = kind
        try validate(for: query)
    }

    public func validate(for query: ExplorerQuery) throws {
        guard reference.rootID == query.rootID,
              reference.owner == query.owner,
              reference.operation == query.operation,
              reference.scope == query.context.scope,
              reference.generations == query.context.generations,
              parentID == query.parentID else {
            throw DiagnosticsContractFailure.stale(query.operation, query.context)
        }
    }

    public var description: String { "ExplorerEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum MaintenanceAction: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case copyFile(
        id: MaintenanceActionID,
        sourceID: UUID,
        sourceRevision: UInt64,
        destinationDirectoryID: UUID,
        destinationRevision: UInt64,
        rootID: UUID,
        owner: ProtectedValueOwner,
        destinationName: SanitizedFileName
    )
    case renameFile(
        id: MaintenanceActionID,
        fileID: UUID,
        expectedRevision: UInt64,
        rootID: UUID,
        owner: ProtectedValueOwner,
        destinationName: SanitizedFileName
    )
    case deleteFile(
        id: MaintenanceActionID,
        fileID: UUID,
        expectedRevision: UInt64,
        rootID: UUID,
        owner: ProtectedValueOwner
    )
    case clearCache(
        id: MaintenanceActionID,
        cacheItemID: UUID,
        expectedRevision: UInt64,
        rootID: UUID,
        owner: ProtectedValueOwner
    )
    case clearStore(
        id: MaintenanceActionID,
        storeOwner: StoreOwner,
        recordID: UUID,
        expectedRevision: UInt64
    )
    case clearDiagnosticHistory(
        id: MaintenanceActionID,
        throughRevision: DiagnosticRevision
    )

    public var id: MaintenanceActionID {
        switch self {
        case .copyFile(let id, _, _, _, _, _, _, _),
             .renameFile(let id, _, _, _, _, _),
             .deleteFile(let id, _, _, _, _),
             .clearCache(let id, _, _, _, _),
             .clearStore(let id, _, _, _),
             .clearDiagnosticHistory(let id, _):
            id
        }
    }

    public var description: String { "MaintenanceAction(<redacted>)" }
    public var debugDescription: String { description }

    public var authority: MaintenanceAuthority {
        switch self {
        case .copyFile(_, _, _, _, _, _, let owner, _),
             .renameFile(_, _, _, _, let owner, _),
             .deleteFile(_, _, _, _, let owner),
             .clearCache(_, _, _, _, let owner):
            .protectedFiles(owner)
        case .clearStore(_, let owner, _, _):
            .store(owner)
        case .clearDiagnosticHistory:
            .diagnostics
        }
    }

    fileprivate var requiredFileScope: (FileAction, UUID, ProtectedValueOwner)? {
        switch self {
        case .copyFile(_, _, _, _, _, let rootID, let owner, _):
            (.copy, rootID, owner)
        case .renameFile(_, _, _, let rootID, let owner, _):
            (.rename, rootID, owner)
        case .deleteFile(_, _, _, let rootID, let owner):
            (.delete, rootID, owner)
        case .clearCache(_, _, _, let rootID, let owner):
            (.delete, rootID, owner)
        case .clearStore, .clearDiagnosticHistory:
            nil
        }
    }

    fileprivate var targetIdentity: String {
        switch self {
        case .copyFile(_, let source, _, let destination, _, let root, _, _):
            "copy:\(root.uuidString):\(source.uuidString):\(destination.uuidString)"
        case .renameFile(_, let file, _, let root, _, _):
            "rename:\(root.uuidString):\(file.uuidString)"
        case .deleteFile(_, let file, _, let root, _):
            "delete:\(root.uuidString):\(file.uuidString)"
        case .clearCache(_, let cache, _, let root, _):
            "cache:\(root.uuidString):\(cache.uuidString)"
        case .clearStore(_, let owner, let record, _):
            "store:\(owner.rawValue):\(record.uuidString)"
        case .clearDiagnosticHistory(_, let revision):
            "diagnostics:\(revision.rawValue)"
        }
    }

    fileprivate func validate(operation: OperationIdentity, context: FrozenContext) throws {
        switch self {
        case .copyFile(_, let sourceID, let sourceRevision, let destinationID, let destinationRevision, _, _, _):
            guard sourceID != destinationID, sourceRevision > 0, destinationRevision > 0 else {
                throw DiagnosticsContractFailure.invalid(operation, context)
            }
        case .renameFile(_, _, let revision, _, _, _),
             .deleteFile(_, _, let revision, _, _),
             .clearCache(_, _, let revision, _, _),
             .clearStore(_, _, _, let revision):
            guard revision > 0 else {
                throw DiagnosticsContractFailure.invalid(operation, context)
            }
        case .clearDiagnosticHistory(_, let revision):
            guard revision.rawValue > 0 else {
                throw DiagnosticsContractFailure.invalid(operation, context)
            }
        }
    }
}

/// Request contains explicit IDs/revisions only; it cannot name an arbitrary path or generic reset.
public struct MaintenanceRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumActions = 64

    public let operation: OperationIdentity
    public let context: FrozenContext
    public let expectedRevision: DiagnosticRevision
    public let actions: [MaintenanceAction]
    public let authority: MaintenanceAuthority

    public init(
        operation: OperationIdentity,
        context: FrozenContext,
        expectedRevision: DiagnosticRevision,
        actions: [MaintenanceAction]
    ) throws {
        guard operation.operationID == context.operationID,
              operation.requestID != nil,
              expectedRevision.rawValue > 0,
              !actions.isEmpty,
              actions.count <= Self.maximumActions,
              Set(actions.map(\.id)).count == actions.count,
              Set(actions.map(\.targetIdentity)).count == actions.count,
              Set(actions.map(\.authority)).count == 1,
              let authority = actions.first?.authority else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        for action in actions {
            try action.validate(operation: operation, context: context)
        }
        self.operation = operation
        self.context = context
        self.expectedRevision = expectedRevision
        self.actions = actions
        self.authority = authority
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        wallClockNow: Date
    ) throws {
        if Task.isCancelled {
            throw DiagnosticsContractFailure.cancelled(operation, context)
        }
        guard operation.operationID == context.operationID,
              context.scope == currentScope,
              context.generations == currentGenerations else {
            throw DiagnosticsContractFailure.stale(operation, context)
        }
        guard !context.isExpired(at: wallClockNow) else {
            throw DiagnosticsContractFailure.expired(operation, context)
        }
    }

    public var description: String { "MaintenanceRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// One-use user approval plus the owner-scoped capability for the exact requested actions.
public struct MaintenanceAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let context: FrozenContext
    public let authority: MaintenanceAuthority
    public let authorizedActionIDs: Set<MaintenanceActionID>
    public let decisionRequest: DecisionRequest
    public let answer: DecisionAnswer
    public let fileScope: FileScope?

    public init(
        operation: OperationIdentity,
        context: FrozenContext,
        authority: MaintenanceAuthority,
        authorizedActionIDs: Set<MaintenanceActionID>,
        decisionRequest: DecisionRequest,
        answer: DecisionAnswer,
        fileScope: FileScope? = nil
    ) throws {
        guard operation.operationID == context.operationID,
              !authorizedActionIDs.isEmpty,
              decisionRequest.choices.contains(.approve),
              decisionRequest.operationID == operation.operationID,
              decisionRequest.attemptID == operation.attemptID,
              decisionRequest.generations == context.generations,
              answer.requestID == decisionRequest.id,
              answer.operationID == operation.operationID,
              answer.attemptID == operation.attemptID,
              answer.generations == context.generations,
              answer.choice == .approve else {
            throw DiagnosticsContractFailure.invalid(operation, context)
        }
        if let fileScope {
            guard fileScope.operation == operation,
                  fileScope.scope == context.scope,
                  fileScope.generations == context.generations,
                  authority == .protectedFiles(fileScope.owner) else {
                throw DiagnosticsContractFailure.invalid(operation, context)
            }
        }
        self.operation = operation
        self.context = context
        self.authority = authority
        self.authorizedActionIDs = authorizedActionIDs
        self.decisionRequest = decisionRequest
        self.answer = answer
        self.fileScope = fileScope
    }

    public func validate(
        _ request: MaintenanceRequest,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        consumedDecisionIDs: Set<DecisionID>,
        wallClockNow: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        try request.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            wallClockNow: wallClockNow
        )
        guard operation == request.operation,
              context == request.context,
              authority == request.authority,
              authorizedActionIDs == Set(request.actions.map(\.id)) else {
            throw DiagnosticsContractFailure.invalid(request.operation, request.context)
        }

        let decisionContext = DecisionValidationContext(
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            generations: context.generations,
            consumedRequestIDs: consumedDecisionIDs
        )
        do {
            let choice = try decisionRequest.validate(answer, in: decisionContext, at: monotonicNow)
            guard choice == .approve else {
                throw DiagnosticsContractFailure.invalid(operation, context)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw DiagnosticsContractFailure.expired(operation, context)
        }

        let fileActions = request.actions.compactMap(\.requiredFileScope)
        if fileActions.isEmpty {
            guard fileScope == nil else {
                throw DiagnosticsContractFailure.invalid(operation, context)
            }
        } else {
            guard let fileScope else {
                throw DiagnosticsContractFailure.invalid(operation, context)
            }
            for (action, rootID, owner) in fileActions {
                guard fileScope.rootID == rootID else {
                    throw DiagnosticsContractFailure.invalid(operation, context)
                }
                try fileScope.validate(
                    action: action,
                    owner: owner,
                    operation: operation,
                    scope: context.scope,
                    generations: context.generations,
                    at: monotonicNow
                )
            }
        }
    }

    public var description: String { "MaintenanceAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

public enum MaintenanceActionOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case committed(EffectReceipt, revision: DiagnosticRevision)
    case failed(Failure)
    case partial(Failure, recoveryEffectID: EffectID)
    case unknown(Failure, recoveryEffectID: EffectID)

    public var description: String { "MaintenanceActionOutcome(<redacted>)" }
    public var debugDescription: String { description }
}

public struct MaintenanceActionResult: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let actionID: MaintenanceActionID
    public let outcome: MaintenanceActionOutcome

    public init(actionID: MaintenanceActionID, outcome: MaintenanceActionOutcome) throws {
        switch outcome {
        case .committed(let receipt, let revision):
            guard receipt.certainty == .confirmed,
                  receipt.evidence.level == .independentlyObserved
                    || receipt.evidence.level == .cryptographicallyVerified,
                  revision.rawValue > 0 else {
                throw DiagnosticsContractFailure.invalid()
            }
        case .failed(let failure):
            guard failure.effectCertainty == .unavailable || failure.effectCertainty == .cancelled,
                  failure.effectCertainty != .cancelled || failure.code == .cancelled,
                  failure.code != .unknownOutcome,
                  failure.code != .partialEffect else {
                throw DiagnosticsContractFailure.invalid()
            }
        case .partial(let failure, _):
            guard failure.code == .partialEffect,
                  failure.effectCertainty == .partial,
                  failure.retry == .afterReconciliation,
                  failure.recoveryAction == .reconcileEffect else {
                throw DiagnosticsContractFailure.invalid()
            }
        case .unknown(let failure, _):
            guard failure.code == .unknownOutcome,
                  failure.effectCertainty == .unknown,
                  failure.retry == .afterReconciliation,
                  failure.recoveryAction == .reconcileEffect else {
                throw DiagnosticsContractFailure.invalid()
            }
        }
        self.actionID = actionID
        self.outcome = outcome
    }

    fileprivate func validate(for request: MaintenanceRequest) throws {
        guard request.actions.contains(where: { $0.id == actionID }) else {
            throw DiagnosticsContractFailure.invalid(request.operation, request.context)
        }
        switch outcome {
        case .committed(let receipt, _):
            guard receipt.operationID == request.operation.operationID,
                  receipt.scope == request.context.scope,
                  receipt.generations == request.context.generations else {
                throw DiagnosticsContractFailure.stale(request.operation, request.context)
            }
        case .failed(let failure), .partial(let failure, _), .unknown(let failure, _):
            if let operationID = failure.operationID, operationID != request.operation.operationID {
                throw DiagnosticsContractFailure.stale(request.operation, request.context)
            }
            if let attemptID = failure.attemptID, attemptID != request.operation.attemptID {
                throw DiagnosticsContractFailure.stale(request.operation, request.context)
            }
            if let scope = failure.scope, scope != request.context.scope {
                throw DiagnosticsContractFailure.stale(request.operation, request.context)
            }
        }
    }

    public var description: String { "MaintenanceActionResult(<redacted>)" }
    public var debugDescription: String { description }
}

/// Per-action evidence preserves confirmed items and keeps unknown work explicitly recoverable.
/// `lastGoodRevision` is the maximum revision reported for committed actions; it does not
/// establish per-action ordering, unique revisions, or transaction atomicity. Concrete persistence
/// adapters must verify the actual committed revisions, transaction ordering, and atomic visibility.
public struct MaintenanceReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let requestID: RequestID
    public let scope: Scope
    public let generations: ContextGenerations
    public let lastGoodRevision: DiagnosticRevision
    public let results: [MaintenanceActionResult]

    public init(
        request: MaintenanceRequest,
        lastGoodRevision: DiagnosticRevision,
        results: [MaintenanceActionResult]
    ) throws {
        guard request.operation.requestID != nil,
              results.count == request.actions.count,
              Set(results.map(\.actionID)).count == results.count,
              Set(results.map(\.actionID)) == Set(request.actions.map(\.id)) else {
            throw DiagnosticsContractFailure.invalid(request.operation, request.context)
        }
        for result in results {
            try result.validate(for: request)
        }
        let committedRevisions = results.compactMap { result -> DiagnosticRevision? in
            guard case .committed(_, let revision) = result.outcome else { return nil }
            return revision
        }
        guard committedRevisions.allSatisfy({ $0.rawValue > request.expectedRevision.rawValue }) else {
            throw DiagnosticsContractFailure.invalid(request.operation, request.context)
        }
        let expectedLastGoodRevision = committedRevisions.max { left, right in
            left.rawValue < right.rawValue
        } ?? request.expectedRevision
        guard lastGoodRevision == expectedLastGoodRevision else {
            throw DiagnosticsContractFailure.invalid(request.operation, request.context)
        }
        self.operation = request.operation
        self.requestID = request.operation.requestID!
        self.scope = request.context.scope
        self.generations = request.context.generations
        self.lastGoodRevision = lastGoodRevision
        self.results = results
    }

    public var description: String { "MaintenanceReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol DiagnosticsPort: Sendable {
    func record(_ event: SanitizedEvent) async throws
    func health(_ scope: HealthScope) async throws -> HealthReport
    func export(_ request: DiagnosticExport) async throws -> ExportLease
    func maintain(_ request: MaintenanceRequest, authorization: MaintenanceAuthorization) async throws -> MaintenanceReceipt
    func inspectFiles(_ request: ExplorerQuery, capability: FileScope) async throws -> [ExplorerEntry]
}
