@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
import Foundation

/// Confines the explorer to owner-registered views and M17's protected file commands.
/// The composition supplies the registered directory and makes the release decision for each preview.
public struct ConfinedExplorerAdapter: Sendable {
    public struct PreviewAdmission: Sendable, CustomDebugStringConvertible {
        public let file: ProtectedFileReference
        public let read: FileScope

        public init(file: ProtectedFileReference, read: FileScope) {
            self.file = file
            self.read = read
        }

        public var debugDescription: String { "ConfinedExplorerAdapter.PreviewAdmission(<redacted>)" }
    }

    /// The directory resolver provides the immutable children for this operation and parent.
    /// The release resolver authorizes the selected immutable file for public preview. A nil
    /// result means no release was authorized. Paths and file extensions cannot grant release.
    public typealias Directory = @Sendable (ExplorerQuery, FileScope) async throws -> [ExplorerEntry]
    public typealias Release = @Sendable (ExplorerEntry, ExplorerQuery) async throws -> PreviewAdmission?

    private let files: ProtectedFileStore
    private let directory: Directory
    private let release: Release
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(files: ProtectedFileStore, directory: @escaping Directory, release: @escaping Release,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.files = files
        self.directory = directory
        self.release = release
        self.clock = clock
        self.wallClock = wallClock
    }

    public func inspectFiles(_ query: ExplorerQuery, capability: FileScope) async throws -> [ExplorerEntry] {
        try validate(query, capability)
        let children = try await directory(query, capability)
        try validate(query, capability)
        guard children.count <= ProtectedFileStore.maximumRecoveryInventoryEntries else {
            throw rejected(.invalidInput, query.operation, query.context.scope)
        }
        var seen = Set<UUID>()
        for child in children {
            try child.validate(for: query)
            let id = child.reference.id
            guard id != query.rootID, id != query.parentID, seen.insert(id).inserted else {
                throw rejected(.integrityFailure, query.operation, query.context.scope)
            }
        }
        let ordered = children.sorted { $0.reference.id.uuidString < $1.reference.id.uuidString }
        let start: Int
        if let cursor = query.cursor {
            guard let index = ordered.firstIndex(where: { $0.reference.id == cursor }) else {
                throw rejected(.staleGeneration, query.operation, query.context.scope)
            }
            start = index + 1
        } else {
            start = 0
        }
        return Array(ordered.dropFirst(start).prefix(query.maximumEntries))
    }

    public func preview(_ entry: ExplorerEntry, in query: ExplorerQuery, capability: FileScope) async throws -> Data {
        guard entry.kind == .file, entry.reference.byteCount <= DiagnosticExport.maximumByteCount else {
            throw rejected(.invalidInput, query.operation, query.context.scope)
        }
        try entry.validate(for: query)
        guard try await inspectFiles(query, capability: capability).contains(entry) else {
            throw rejected(.staleGeneration, query.operation, query.context.scope)
        }
        guard let approval = try await release(entry, query) else {
            throw rejected(.userRejected, query.operation, query.context.scope)
        }
        try validate(query, capability)
        let observed = entry.reference
        let actual = approval.file
        // Explorer rows are bound to the browsing attempt. M17 receives the original stored
        // file reference and its own read approval, with the exact same immutable subject.
        guard actual.id == observed.id, actual.rootID == observed.rootID, actual.owner == observed.owner,
              actual.scope == observed.scope, actual.generations == observed.generations,
              actual.byteCount == observed.byteCount, actual.digest == observed.digest,
              actual.revision == observed.revision else {
            throw rejected(.staleGeneration, query.operation, query.context.scope)
        }
        let deadline = MonotonicDeadline(instant: min(query.deadline.instant,
            capability.deadline.instant, approval.read.deadline.instant))
        let receipt = try await files.files(.read(actual, leaseDeadline: deadline), authorization: approval.read)
        try validate(query, capability)
        let lease: ProtectedFileReadLease
        switch receipt.outcome {
        case .readLease(let value): lease = value
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw rejected(.invariantViolation, query.operation, query.context.scope)
        }
        var result = Data()
        try await files.withBorrowedFile(lease, authorization: approval.read) { bytes in
            try validate(query, capability)
            result = Data(bytes)
        }
        try validate(query, capability)
        return result
    }

    private func validate(_ query: ExplorerQuery, _ capability: FileScope) throws {
        if Task.isCancelled { throw rejected(.cancelled, query.operation, query.context.scope) }
        try query.validate(capability: capability, currentScope: query.context.scope,
                           currentGenerations: query.context.generations, wallClockNow: wallClock(),
                           monotonicNow: clock.now())
    }

    private func rejected(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        let cancelled = code == .cancelled
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: cancelled ? .cancellation : .security, code: code,
            phase: uncertain ? .observing : .validating, retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}

extension ConfinedExplorerAdapter {
    /// The selected diagnostics can be staged by the composition's existing protected
    /// artifact source. The projection deliberately excludes names, paths and correlation IDs.
    public static func archiveBytes(events: [SanitizedEvent], for request: DiagnosticExport) throws -> Data {
        struct Row: Encodable {
            let category: String
            let code: UInt16
            let occurredAt: Double
        }

        guard events.count <= request.maximumEntries, events.allSatisfy({ request.categories.contains($0.category) }) else {
            throw Failure(classification: .init(domain: .security, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.context.scope)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(events.map {
            Row(category: $0.category.rawValue, code: $0.code.rawValue, occurredAt: $0.occurredAt.timeIntervalSince1970)
        })
    }

    /// P19 retains the promoted archive. M17 lends a distinct temporary copy for the
    /// one-use handoff, so draining the handoff does not retire the durable output.
    @_spi(PrivateStore)
    public func prepareExport(_ request: DiagnosticExport, handoffID: UUID, events: [SanitizedEvent],
                              file: ProtectedFileReference, expected: StoreRevision, batchID: UUID, write: FileScope,
                              repository: DiagnosticsRepository, leases: ProtectedFileExportLeaseRegistry) async throws -> ExportLease {
        try validate(request)
        let scope = request.context.scope
        let generations = request.context.generations
        let bytes = try Self.archiveBytes(events: events, for: request)
        guard file.owner == .diagnostics, file.operation == request.operation, file.id == handoffID, file.id != batchID,
              file.scope == scope, file.generations == generations, file.revision == 2,
              expected.scope == scope, expected.generations == generations, expected.value == request.revision.rawValue,
              UInt64(bytes.count) <= request.maximumBytes, file.byteCount == UInt64(bytes.count),
              file.digest.bytes == Data(SHA256.hash(data: bytes)), write.rootID == file.rootID else {
            throw rejected(.integrityFailure, request.operation, scope)
        }
        let stage = try ProtectedFileStage(id: batchID, source: .existing(file), operation: request.operation,
            scope: scope, generations: generations, digest: file.digest, byteCount: file.byteCount,
            deadline: .init(instant: min(request.deadline.instant, write.deadline.instant)))
        try ProtectedFileCommand.stage(stage).validate(authorization: write, at: clock.now())
        let receipt = try await repository.retainExport(request, file: file, expected: expected, batchID: batchID)
        if case .unknown(let failure) = receipt.disposition { throw failure }
        guard receipt.batchID == batchID, receipt.expectedRevision == expected,
              receipt.resultingRevision == (try expected.successor()) else {
            throw rejected(.unknownOutcome, request.operation, scope)
        }
        try validate(request)
        let copy = try await files.files(.stage(stage), authorization: write)
        switch copy.outcome {
        case .staged(let output):
            guard output.id == stage.id, output.digest == file.digest, output.byteCount == file.byteCount else {
                throw rejected(.unknownOutcome, request.operation, scope)
            }
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw rejected(.invariantViolation, request.operation, scope)
        }
        try validate(request)
        let now = clock.now()
        let lease = try ExportLease(id: handoffID, stagedOutputID: stage.id, rootID: file.rootID,
            handoffID: handoffID, owner: .diagnostics, protection: request.protection, operation: request.operation,
            scope: scope, generations: generations, deadline: request.deadline, issuedAt: now)
        let authority = try VaultScope(owner: .diagnostics, operation: request.operation, scope: scope,
            generations: generations, allowedActions: [.export], allowedPurposes: [.diagnosticsExport], deadline: request.deadline)
        try leases.claim(lease, authorization: authority, at: now)
        return lease
    }

    /// The caller supplies the approved recipient transport and a synchronous final admission
    /// check. M17 consumes the exact claimed lease before delivering the protected bytes.
    @_spi(PrivateStore)
    public func handoff(_ request: DiagnosticExport, lease: ExportLease, handoffID: UUID,
                        read: FileScope, repository: DiagnosticsRepository,
                        revalidateDestination: @Sendable (ExportProtection) throws -> Void,
                        deliver: @Sendable (UnsafeRawBufferPointer) throws -> EffectReceipt) async throws -> EffectReceipt {
        try validate(request, lease: lease, handoffID: handoffID)
        let scope = request.context.scope
        let key = DiagnosticRecordKey(scope: scope, kind: .export, id: handoffID)
        guard let record = try await repository.read(key, generations: request.context.generations, deadline: lease.deadline),
              case .retainedExport(let file) = record.value.content, file.rootID == lease.rootID,
              file.operation == request.operation, file.revision == 2, file.byteCount <= request.maximumBytes else {
            throw rejected(.staleGeneration, request.operation, scope)
        }

        var entered = false
        var observed: EffectReceipt?
        do {
            try await files.withExportOutput(lease, authorization: read) { bytes in
                try validate(request, lease: lease, handoffID: handoffID)
                var hash = SHA256()
                hash.update(bufferPointer: bytes)
                guard UInt64(bytes.count) == file.byteCount, file.digest.bytes == Data(hash.finalize()) else {
                    throw rejected(.integrityFailure, request.operation, scope)
                }
                try revalidateDestination(request.protection)
                try validate(request, lease: lease, handoffID: handoffID)
                entered = true
                let result = try deliver(bytes)
                guard result.operationID == request.operation.operationID,
                      result.effectID.rawValue == handoffID,
                      result.scope == scope, result.generations == request.context.generations,
                      result.recordedAt.timeIntervalSince1970.isFinite,
                      result.certainty != .confirmed || result.evidence.level == .independentlyObserved
                          || result.evidence.level == .cryptographicallyVerified else {
                    throw rejected(.unknownOutcome, request.operation, scope)
                }
                observed = result
            }
        } catch {
            if let observed { return observed }
            if entered { throw rejected(.unknownOutcome, request.operation, scope) }
            throw error
        }
        guard let observed else { throw rejected(.unknownOutcome, request.operation, scope) }
        return observed
    }

    private func validate(_ request: DiagnosticExport, lease: ExportLease? = nil, handoffID: UUID? = nil) throws {
        let scope = request.context.scope
        let generations = request.context.generations
        if Task.isCancelled { throw rejected(.cancelled, request.operation, scope) }
        if let lease, let handoffID {
            try request.validate(lease: lease, handoffID: handoffID, currentScope: scope,
                currentGenerations: generations, wallClockNow: wallClock(), monotonicNow: clock.now())
        } else {
            try request.validate(currentScope: scope, currentGenerations: generations, wallClockNow: wallClock(),
                monotonicNow: clock.now())
        }
    }
}
