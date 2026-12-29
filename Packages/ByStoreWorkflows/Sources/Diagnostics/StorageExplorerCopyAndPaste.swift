import ByStoreDomain
import Foundation

/// M18's in-memory clipboard and paste review for one protected Explorer root.
public struct StorageExplorerCopyAndPaste: Sendable {
    public struct Clipboard: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let entries: [ExplorerEntry]
        fileprivate let source: ExplorerQuery
        fileprivate let deadline: MonotonicDeadline

        public var description: String { "StorageExplorerCopyAndPaste.Clipboard(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum ConflictChoice: Sendable {
        case rename(sourceID: UUID, name: SanitizedFileName)
        case cancelRemaining
    }

    public struct Item: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum State: Sendable, Equatable {
            case ready(MaintenanceAction)
            case needsName(SanitizedFileName)
            case cancelled
        }

        public let source: ExplorerEntry
        public let state: State
        public var description: String { "StorageExplorerCopyAndPaste.Item(<redacted>)" }
        public var debugDescription: String { description }

        fileprivate var action: MaintenanceAction? {
            guard case .ready(let action) = state else { return nil }
            return action
        }

        fileprivate var needsName: Bool {
            if case .needsName = state { return true }
            return false
        }
    }

    public struct Review: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let items: [Item]
        /// Issued after each conflicting item receives an explicit name or is cancelled.
        public let request: MaintenanceRequest?
        fileprivate let clipboard: Clipboard
        fileprivate let destination: ProtectedFileReference
        fileprivate let query: ExplorerQuery
        fileprivate let capability: FileScope
        fileprivate let expectedRevision: DiagnosticRevision

        fileprivate init(items: [Item], clipboard: Clipboard, destination: ProtectedFileReference,
                         query: ExplorerQuery, capability: FileScope, expectedRevision: DiagnosticRevision) throws {
            self.items = items
            self.clipboard = clipboard
            self.destination = destination
            self.query = query
            self.capability = capability
            self.expectedRevision = expectedRevision
            let actions = items.compactMap(\.action)
            if actions.isEmpty || items.contains(where: \.needsName) {
                request = nil
            } else {
                request = try MaintenanceRequest(operation: query.operation, context: query.context,
                    expectedRevision: expectedRevision, actions: actions)
            }
        }

        public var description: String { "StorageExplorerCopyAndPaste.Review(<redacted>)" }
        public var debugDescription: String { description }
    }

    private let current: StorageExplorerAndExport.Current
    private let occupants: StorageExplorerRenaming.Occupants
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(current: @escaping StorageExplorerAndExport.Current,
                occupants: @escaping StorageExplorerRenaming.Occupants,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.current = current
        self.occupants = occupants
        self.clock = clock
        self.wallClock = wallClock
    }

    public func copy(_ selection: [ExplorerEntry], in query: ExplorerQuery, capability: FileScope) async throws -> Clipboard {
        guard !selection.isEmpty, selection.count <= MaintenanceRequest.maximumActions else {
            throw failure(.invalidInput, for: query)
        }
        try query.validate(selection)
        _ = try await authorizeDirectory(query, capability: capability)
        return Clipboard(entries: selection, source: query,
            deadline: .init(instant: min(query.deadline.instant, capability.deadline.instant)))
    }

    public func preparePaste(_ clipboard: Clipboard, into directory: ExplorerEntry, in query: ExplorerQuery,
                             capability: FileScope, expectedRevision: DiagnosticRevision) async throws -> Review {
        let destination = directory.reference
        guard directory.kind == .directory, destination.id == query.parentID,
              query.operation.requestID != nil, expectedRevision.rawValue > 0 else {
            throw failure(.invalidInput, for: query)
        }
        guard destination.rootID == query.rootID, destination.owner == query.owner,
              destination.scope == query.context.scope, destination.generations == query.context.generations,
              clipboard.source.rootID == query.rootID, clipboard.source.owner == query.owner,
              clipboard.source.context.scope == query.context.scope,
              clipboard.source.context.generations == query.context.generations else {
            throw failure(.staleGeneration, for: query)
        }
        guard !clipboard.entries.contains(where: { $0.reference.id == destination.id }) else {
            throw failure(.invalidInput, for: query)
        }

        let names = Set(clipboard.entries.map(\.name))
        let occupied = try await occupiedNames(names, query: query, capability: capability, clipboard: clipboard)
        var reserved = Set(occupied.keys)
        let items = clipboard.entries.map { source in
            guard reserved.insert(source.name).inserted else {
                return Item(source: source, state: .needsName(source.name))
            }
            return copyItem(source, name: source.name, destination: destination)
        }
        return try Review(items: items, clipboard: clipboard, destination: destination,
                          query: query, capability: capability, expectedRevision: expectedRevision)
    }

    /// One user choice can resolve one name, show another collision, or cancel the remaining conflicts.
    public func resolve(_ choice: ConflictChoice, in review: Review) async throws -> Review {
        let query = review.query
        try checkTime(query, clipboard: review.clipboard)
        var items = review.items
        switch choice {
        case .cancelRemaining:
            items = items.map { $0.needsName ? Item(source: $0.source, state: .cancelled) : $0 }
        case .rename(let sourceID, let name):
            guard let index = items.firstIndex(where: { $0.source.reference.id == sourceID && $0.needsName }) else {
                throw failure(.invalidInput, for: query)
            }
            let reserved = items.contains { item in
                guard let action = item.action, case .copyFile(_, _, _, _, _, _, _, let target) = action else { return false }
                return target == name
            }
            let occupied = try await occupiedNames([name], query: query, capability: review.capability,
                                                   clipboard: review.clipboard)
            let source = items[index].source
            items[index] = reserved || occupied[name] != nil ? Item(source: source, state: .needsName(name))
                : copyItem(source, name: name, destination: review.destination)
        }
        return try Review(items: items, clipboard: review.clipboard, destination: review.destination,
                          query: query, capability: review.capability, expectedRevision: review.expectedRevision)
    }

    /// M18's owner consumes approval and rechecks the exact source, destination and namespace in its write fence.
    public func paste(_ review: Review, authorization: MaintenanceAuthorization,
                      using diagnostics: any DiagnosticsPort) async throws -> MaintenanceReceipt {
        let query = review.query
        guard let request = review.request else { throw failure(.invalidInput, for: query) }
        let authority = try await authorizeDirectory(query, capability: review.capability, clipboard: review.clipboard)
        try authorization.validate(request, currentScope: authority.scope, currentGenerations: authority.generations,
            consumedDecisionIDs: [], wallClockNow: wallClock(), monotonicNow: clock.now())
        try checkTime(query, clipboard: review.clipboard)
        let receipt: MaintenanceReceipt
        do {
            receipt = try await diagnostics.maintain(request, authorization: authorization)
        } catch let problem as Failure {
            throw problem
        } catch {
            throw failure(.unknownOutcome, for: query)
        }
        guard receipt.operation == request.operation, receipt.requestID == request.operation.requestID,
              receipt.scope == request.context.scope, receipt.generations == request.context.generations,
              let verified = try? MaintenanceReceipt(request: request, lastGoodRevision: receipt.lastGoodRevision,
                                                      results: receipt.results) else {
            throw failure(.unknownOutcome, for: query)
        }
        return verified
    }

    private func copyItem(_ source: ExplorerEntry, name: SanitizedFileName,
                          destination: ProtectedFileReference) -> Item {
        Item(source: source, state: .ready(.copyFile(id: .init(rawValue: UUID()), sourceID: source.reference.id,
            sourceRevision: source.reference.revision, destinationDirectoryID: destination.id,
            destinationRevision: destination.revision, rootID: destination.rootID, owner: destination.owner,
            destinationName: name)))
    }

    private func occupiedNames(_ names: Set<SanitizedFileName>, query: ExplorerQuery, capability: FileScope,
                               clipboard: Clipboard) async throws -> [SanitizedFileName: UUID] {
        _ = try await authorizeDirectory(query, capability: capability, clipboard: clipboard)
        let existing = try await scopedRead(for: query) {
            try await occupants(query, capability, names.sorted { $0.value < $1.value })
        }
        _ = try await authorizeDirectory(query, capability: capability, clipboard: clipboard)
        guard existing.count <= names.count, existing.keys.allSatisfy(names.contains) else {
            throw failure(.integrityFailure, for: query)
        }
        return existing
    }

    private func authorizeDirectory(_ query: ExplorerQuery, capability: FileScope, clipboard: Clipboard? = nil)
        async throws -> StorageExplorerAndExport.Authority {
        try checkTime(query, clipboard: clipboard)
        let authority = try await scopedRead(for: query) { try await current(query.context.scope) }
        try checkTime(query, clipboard: clipboard)
        guard authority.configurationRevision == query.context.configurationRevision else {
            throw failure(.staleGeneration, for: query)
        }
        try query.validate(capability: capability, currentScope: authority.scope, currentGenerations: authority.generations,
                           wallClockNow: wallClock(), monotonicNow: clock.now())
        return authority
    }

    private func checkTime(_ query: ExplorerQuery, clipboard: Clipboard?) throws {
        if Task.isCancelled { throw failure(.cancelled, for: query) }
        let wallNow = wallClock()
        let monotonicNow = clock.now()
        guard !query.context.isExpired(at: wallNow), !query.deadline.isExpired(at: monotonicNow),
              clipboard.map({ !$0.source.context.isExpired(at: wallNow) && !$0.deadline.isExpired(at: monotonicNow) }) ?? true
        else { throw failure(.deadlineExceeded, for: query) }
    }

    private func scopedRead<Result: Sendable>(for query: ExplorerQuery,
                                               _ read: () async throws -> Result) async throws -> Result {
        do {
            return try await read()
        } catch is CancellationError {
            throw failure(.cancelled, for: query)
        } catch let problem as Failure {
            throw problem
        } catch {
            throw failure(.unavailable, for: query)
        }
    }

    private func failure(_ code: FailureCode, for query: ExplorerQuery) -> Failure {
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
        return Failure(classification: classification, operationID: query.operation.operationID,
                       attemptID: query.operation.attemptID, scope: query.context.scope)
    }
}
