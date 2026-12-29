import ByStoreDomain
import Foundation

/// Plans bounded Explorer renames from one admitted directory and submits the reviewed actions through M18.
public struct StorageExplorerRenaming: Sendable {
    public struct Issue: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Reason: Sendable, Equatable { case unchanged, nameTooLong, occupied }
        public let fileID: UUID
        public let destinationName: SanitizedFileName?
        public let reason: Reason
        public var description: String { "StorageExplorerRenaming.Issue(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Review: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let request: MaintenanceRequest?
        public let issues: [Issue]
        public var description: String { "StorageExplorerRenaming.Review(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// Resolves the proposed leaf names against the entire authorized parent, including entries
    /// outside the current Explorer page. The owner uses its confined namespace rules.
    public typealias Occupants = @Sendable (
        ExplorerQuery, FileScope, [SanitizedFileName]
    ) async throws -> [SanitizedFileName: UUID]

    private let current: StorageExplorerAndExport.Current
    private let occupants: Occupants
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(current: @escaping StorageExplorerAndExport.Current, occupants: @escaping Occupants,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.current = current
        self.occupants = occupants
        self.clock = clock
        self.wallClock = wallClock
    }

    public func prepare(
        _ selected: [ExplorerEntry], in query: ExplorerQuery, capability: FileScope,
        name: String, operation: OperationIdentity, context: FrozenContext, expectedRevision: DiagnosticRevision
    ) async throws -> Review {
        guard !selected.isEmpty, selected.count <= MaintenanceRequest.maximumActions,
              operation.operationID == context.operationID, operation.requestID != nil, expectedRevision.rawValue > 0 else {
            throw failure(.invalidInput, for: operation, scope: context.scope)
        }
        guard query.context.scope == context.scope, query.context.generations == context.generations,
              query.context.configurationRevision == context.configurationRevision else {
            throw failure(.staleGeneration, for: operation, scope: context.scope)
        }
        guard name.utf8.count <= SanitizedFileName.maximumUTF8Count,
              let base = try? SanitizedFileName(name.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw failure(.invalidInput, for: operation, scope: context.scope)
        }
        try query.validate(selected)
        try await checkDirectory(query, capability: capability, operation: operation, context: context)

        var proposed: [(entry: ExplorerEntry, name: SanitizedFileName)] = []
        var issues: [UUID: Issue] = [:]
        for (index, entry) in selected.enumerated() {
            let candidate: SanitizedFileName
            if selected.count == 1 {
                candidate = base
            } else {
                let ext = (entry.name.value as NSString).pathExtension
                let stem = "\(base.value)_\(index + 1)"
                let newName = ext.isEmpty ? stem : "\(stem).\(ext)"
                guard let bounded = try? SanitizedFileName(newName) else {
                    issues[entry.reference.id] = Issue(fileID: entry.reference.id, destinationName: nil, reason: .nameTooLong)
                    continue
                }
                candidate = bounded
            }
            if candidate == entry.name {
                issues[entry.reference.id] = Issue(fileID: entry.reference.id, destinationName: candidate, reason: .unchanged)
            } else {
                proposed.append((entry, candidate))
            }
        }

        guard !proposed.isEmpty else {
            return Review(request: nil, issues: selected.compactMap { issues[$0.reference.id] })
        }
        let names = proposed.map { $0.name }
        let existing = try await scopedRead(for: operation, scope: context.scope) {
            try await occupants(query, capability, names)
        }
        try await checkDirectory(query, capability: capability, operation: operation, context: context)
        guard existing.count <= names.count, Set(existing.keys).isSubset(of: Set(names)) else {
            throw failure(.integrityFailure, for: operation, scope: context.scope)
        }

        var actions: [MaintenanceAction] = []
        for (entry, candidate) in proposed {
            let file = entry.reference
            if let occupant = existing[candidate], occupant != file.id {
                issues[file.id] = Issue(fileID: file.id, destinationName: candidate, reason: .occupied)
                continue
            }
            actions.append(.renameFile(id: .init(rawValue: UUID()), fileID: file.id, expectedRevision: file.revision,
                                       rootID: file.rootID, owner: file.owner, destinationName: candidate))
        }
        let request: MaintenanceRequest? = actions.isEmpty ? nil : try MaintenanceRequest(
            operation: operation, context: context, expectedRevision: expectedRevision, actions: actions
        )
        return Review(request: request, issues: selected.compactMap { issues[$0.reference.id] })
    }

    /// The owner consumes the approval and rechecks file identity and name availability inside its mutation fence.
    public func apply(_ review: Review, authorization: MaintenanceAuthorization,
                      using diagnostics: any DiagnosticsPort) async throws -> MaintenanceReceipt {
        guard let request = review.request else {
            throw failure(.invalidInput, for: authorization.operation, scope: authorization.context.scope)
        }
        try request.validate(currentScope: request.context.scope, currentGenerations: request.context.generations,
                             wallClockNow: wallClock())
        let authority = try await scopedRead(for: request.operation, scope: request.context.scope) {
            try await current(request.context.scope)
        }
        guard authority.configurationRevision == request.context.configurationRevision else {
            throw failure(.staleGeneration, for: request.operation, scope: request.context.scope)
        }
        try authorization.validate(request, currentScope: authority.scope, currentGenerations: authority.generations,
            consumedDecisionIDs: [], wallClockNow: wallClock(), monotonicNow: clock.now())
        let receipt: MaintenanceReceipt
        do {
            receipt = try await diagnostics.maintain(request, authorization: authorization)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw failure(.unknownOutcome, for: request.operation, scope: request.context.scope)
        }
        guard receipt.operation == request.operation, receipt.requestID == request.operation.requestID,
              receipt.scope == request.context.scope, receipt.generations == request.context.generations,
              let valid = try? MaintenanceReceipt(request: request, lastGoodRevision: receipt.lastGoodRevision,
                                                   results: receipt.results) else {
            throw failure(.unknownOutcome, for: request.operation, scope: request.context.scope)
        }
        return valid
    }

    private func checkDirectory(_ query: ExplorerQuery, capability: FileScope,
                                operation: OperationIdentity, context: FrozenContext) async throws {
        try checkTime(operation: operation, context: context, deadline: query.deadline)
        let authority = try await scopedRead(for: operation, scope: context.scope) {
            try await current(query.context.scope)
        }
        try checkTime(operation: operation, context: context, deadline: query.deadline)
        guard authority.configurationRevision == context.configurationRevision else {
            throw failure(.staleGeneration, for: operation, scope: context.scope)
        }
        try query.validate(capability: capability, currentScope: authority.scope,
            currentGenerations: authority.generations, wallClockNow: wallClock(), monotonicNow: clock.now())
    }

    private func checkTime(operation: OperationIdentity, context: FrozenContext, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, for: operation, scope: context.scope) }
        guard !context.isExpired(at: wallClock()), !deadline.isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, for: operation, scope: context.scope)
        }
    }

    private func scopedRead<Value: Sendable>(for operation: OperationIdentity, scope: Scope,
                                             _ read: () async throws -> Value) async throws -> Value {
        do {
            return try await read()
        } catch is CancellationError {
            throw failure(.cancelled, for: operation, scope: scope)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw failure(.unavailable, for: operation, scope: scope)
        }
    }

    private func failure(_ code: FailureCode, for operation: OperationIdentity, scope: Scope) -> Failure {
        let classification: FailureClassification
        switch code {
        case .cancelled, .deadlineExceeded, .staleGeneration:
            classification = .init(domain: code == .staleGeneration ? .authorization : .cancellation,
                code: code, phase: .validating, retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
                recoveryAction: .startNewAttempt)
        case .unknownOutcome:
            classification = .init(domain: .persistence, code: code, phase: .observing, retry: .afterReconciliation,
                                   effectCertainty: .unknown, recoveryAction: .reconcileEffect)
        default:
            classification = .init(domain: .security, code: code, phase: .validating, retry: .never,
                                   effectCertainty: .unavailable, recoveryAction: .none)
        }
        return Failure(classification: classification, operationID: operation.operationID,
                       attemptID: operation.attemptID, scope: scope)
    }
}
