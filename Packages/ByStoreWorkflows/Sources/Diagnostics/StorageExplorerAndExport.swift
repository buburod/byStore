import ByStoreDomain
import Foundation

/// M18 admits a directory, preview, or export against the same frozen operation context.
public struct StorageExplorerAndExport: Sendable {
    public struct Authority: Sendable, CustomDebugStringConvertible {
        public let scope: Scope
        public let generations: ContextGenerations
        public let configurationRevision: ConfigurationRevision

        public init(scope: Scope, generations: ContextGenerations, configurationRevision: ConfigurationRevision) {
            self.scope = scope
            self.generations = generations
            self.configurationRevision = configurationRevision
        }

        public var debugDescription: String { "StorageExplorerAndExport.Authority(<redacted>)" }
    }

    /// The release policy is resolved by the owning adapter before any bytes are borrowed.
    public struct Preview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let entry: ExplorerEntry
        public let bytes: Data

        public var description: String { "StorageExplorerAndExport.Preview(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias Current = @Sendable (Scope) async throws -> Authority
    public typealias List = @Sendable (ExplorerQuery, FileScope) async throws -> [ExplorerEntry]
    public typealias Read = @Sendable (ExplorerEntry, ExplorerQuery, FileScope) async throws -> Data
    public typealias Issue = @Sendable (DiagnosticExport, UUID) async throws -> ExportLease

    private let current: Current
    private let list: List
    private let read: Read
    private let issue: Issue
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(current: @escaping Current, list: @escaping List, read: @escaping Read, issue: @escaping Issue,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.current = current
        self.list = list
        self.read = read
        self.issue = issue
        self.clock = clock
        self.wallClock = wallClock
    }

    public func inspectFiles(_ request: ExplorerQuery, capability: FileScope) async throws -> [ExplorerEntry] {
        try await admit(request, capability)
        let entries = try await list(request, capability)
        try await admit(request, capability)
        try request.validate(entries)
        return entries
    }

    public func preview(_ entry: ExplorerEntry, in directory: ExplorerQuery, capability: FileScope) async throws -> Preview {
        try await admit(directory, capability)
        try entry.validate(for: directory)
        guard entry.kind == .file, entry.reference.byteCount <= DiagnosticExport.maximumByteCount else {
            throw failure(.invalidInput, directory.operation, directory.context.scope)
        }
        let bytes = try await read(entry, directory, capability)
        try await admit(directory, capability)
        guard UInt64(bytes.count) == entry.reference.byteCount else {
            throw failure(.integrityFailure, directory.operation, directory.context.scope)
        }
        return Preview(entry: entry, bytes: bytes)
    }

    public func export(_ request: DiagnosticExport, handoffID: UUID) async throws -> ExportLease {
        let authorized = try await admit(request.operation, request.context, request.deadline)
        try request.validate(currentScope: authorized.scope, currentGenerations: authorized.generations,
            wallClockNow: wallClock(), monotonicNow: clock.now())
        let lease = try await issue(request, handoffID)
        let current = try await admit(request.operation, request.context, request.deadline)
        try request.validate(lease: lease, handoffID: handoffID, currentScope: current.scope,
            currentGenerations: current.generations, wallClockNow: wallClock(), monotonicNow: clock.now())
        return lease
    }

    private func admit(_ request: ExplorerQuery, _ capability: FileScope) async throws {
        let authority = try await admit(request.operation, request.context, request.deadline)
        try request.validate(capability: capability, currentScope: authority.scope,
            currentGenerations: authority.generations, wallClockNow: wallClock(), monotonicNow: clock.now())
    }

    private func admit(_ operation: OperationIdentity, _ context: FrozenContext,
                       _ deadline: MonotonicDeadline) async throws -> Authority {
        try checkTime(operation, context, deadline)
        let authority = try await current(context.scope)
        try checkTime(operation, context, deadline)
        guard authority.scope == context.scope, authority.generations == context.generations,
              authority.configurationRevision == context.configurationRevision else {
            throw failure(.staleGeneration, operation, context.scope)
        }
        return authority
    }

    private func checkTime(_ operation: OperationIdentity, _ context: FrozenContext,
                           _ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, operation, context.scope) }
        guard !deadline.isExpired(at: clock.now()), !context.isExpired(at: wallClock()) else {
            throw failure(.deadlineExceeded, operation, context.scope)
        }
    }

    private func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled ? .cancellation : .security, code: code,
            phase: .validating, retry: cancelled ? .newAttempt : .never,
            effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: cancelled ? .startNewAttempt : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
