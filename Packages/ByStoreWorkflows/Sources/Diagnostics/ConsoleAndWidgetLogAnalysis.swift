import ByStoreDomain
import Foundation

/// One M18 viewing session. Composition supplies the confined read and staging adapters.
public actor ConsoleAndWidgetLogAnalysis {
    public static let maximumReadBytes = 15 * 1_024 * 1_024

    public struct Request: Sendable, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let context: FrozenContext
        public let source: ConsoleLogSource
        public let access: FileScope
        public let deadline: MonotonicDeadline

        public init(operation: OperationIdentity, context: FrozenContext, source: ConsoleLogSource,
                    access: FileScope, deadline: MonotonicDeadline) {
            self.operation = operation
            self.context = context
            self.source = source
            self.access = access
            self.deadline = deadline
        }

        public var debugDescription: String { "ConsoleAndWidgetLogAnalysis.Request(<redacted>)" }
    }

    /// The reader returns a bounded replacement window. Its prefix flag marks a tail read
    /// that can begin midway through a line. Source bytes stay inside the owner boundary.
    public struct Window: Sendable, CustomDebugStringConvertible {
        public enum Content: Sendable, CustomDebugStringConvertible {
            case events([SanitizedEvent])
            case text(Data, prefixTruncated: Bool)

            public var debugDescription: String { "ConsoleAndWidgetLogAnalysis.Content(<redacted>)" }
        }

        public let revision: DiagnosticRevision
        public let content: Content

        public init(revision: DiagnosticRevision, content: Content) {
            self.revision = revision
            self.content = content
        }

        public var debugDescription: String { "ConsoleAndWidgetLogAnalysis.Window(<redacted>)" }
    }

    /// The owner adapter binds this handle to the exact selected source and FileScope.
    /// It enforces the byte and deadline bounds before I/O, wakes pending reads on
    /// cancellation, and releases security-scoped access only after borrowers drain.
    public struct Watch: Sendable {
        fileprivate let next: @Sendable () async throws -> Window?
        fileprivate let cancelAndDrain: @Sendable () async throws -> Void

        public init(next: @escaping @Sendable () async throws -> Window?,
                    cancelAndDrain: @escaping @Sendable () async throws -> Void) {
            self.next = next
            self.cancelAndDrain = cancelAndDrain
        }
    }

    public struct View: Sendable, CustomDebugStringConvertible {
        public let settings: ConsoleLogSessionSettings
        public let lines: [String]
        public let matchingIndices: [Int]
        public let focusedMatch: Int?
        public let withheldLineCount: Int
        public let truncated: Bool

        public var debugDescription: String { "ConsoleAndWidgetLogAnalysis.View(<redacted>)" }
    }

    public typealias Current = @Sendable (Scope) async throws -> HealthDiagnostics.Authority
    public typealias Open = @Sendable (Request, Int) async throws -> Watch
    public typealias StageExport = @Sendable (DiagnosticExport, UUID, Data) async throws -> ExportLease
    public typealias RevokeExport = @Sendable (ExportLease) async throws -> Void

    private struct Selection: Sendable {
        let id = UUID()
        let request: Request
        let watch: Watch
    }

    private struct Line: Sendable {
        let category: SanitizedEventCategory
        let code: SanitizedEventCode
        let timestamp: Date?

        var message: String { "\(category.rawValue) \(code.rawValue)" }
    }

    private struct Display: Sendable {
        let id = UUID()
        let selectionID: UUID
        let revision: DiagnosticRevision
        let lines: [Line]
        let withheld: Int
        let truncated: Bool
    }

    private let current: Current
    private let open: Open
    private let stage: StageExport
    private let revoke: RevokeExport
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    private var selection: Selection?
    private var retainedWatch: Selection?
    private var borrower: Task<Window?, any Error>?
    private var readID: UUID?
    private var displayContext: FrozenContext?
    private var opening: Task<Void, any Error>?
    private var closing: Task<Void, any Error>?
    private var draining: Task<Void, any Error>?

    private var changing: Bool { opening != nil || closing != nil || draining != nil }

    private var settings = ConsoleLogSessionSettings()
    private var display: Display?
    private var query = ""
    private var focusedMatch = 0
    public private(set) var cleanupFailure: Failure?

    public init(current: @escaping Current, open: @escaping Open, stage: @escaping StageExport,
                revoke: @escaping RevokeExport, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.current = current
        self.open = open
        self.stage = stage
        self.revoke = revoke
        self.clock = clock
        self.wallClock = wallClock
    }

    /// Invalid replacement requests leave the last authorized observation available.
    public func select(_ request: Request) async throws {
        guard !changing, retainedWatch == nil else { throw failure(.unavailable, request) }
        let pending = Task { try await replace(request) }
        opening = pending
        defer { opening = nil }
        try await withTaskCancellationHandler {
            try await pending.value
        } onCancel: {
            pending.cancel()
        }
    }

    private func replace(_ request: Request) async throws {
        do {
            _ = try await admit(request)
            try await drainWatch()
            _ = try await admit(request)
            let watch = try await open(request, Self.maximumReadBytes)
            selection = Selection(request: request, watch: watch)
            do {
                _ = try await admit(request)
                if let prior = displayContext,
                   prior.scope != request.context.scope || prior.generations != request.context.generations {
                    display = nil
                    settings = ConsoleLogSessionSettings()
                    query = ""
                }
            } catch {
                await retireAfterRead()
                throw error
            }
        } catch {
            throw redacted(error, request)
        }
    }

    /// Composition calls next in its observation task. There is only one borrower at a time.
    /// Revocation, expiry and cancellation never publish a late result.
    public func next() async throws -> View? {
        guard let selected = selection, !changing, readID == nil else { return nil }
        let request = selected.request
        let admittedRead = UUID()
        readID = admittedRead
        defer {
            if readID == admittedRead, retainedWatch == nil {
                readID = nil
                borrower = nil
            }
        }
        do {
            _ = try await admit(request)
            guard selection?.id == selected.id, !changing, readID == admittedRead else {
                throw failure(.staleGeneration, request)
            }
            let pending = Task { try await selected.watch.next() }
            borrower = pending
            let window = try await withTaskCancellationHandler {
                try await pending.value
            } onCancel: {
                pending.cancel()
            }
            let authority = try await admit(request)
            guard selection?.id == selected.id, !changing else { throw failure(.staleGeneration, request) }
            guard let window else {
                try await close()
                return nil
            }
            guard window.revision == authority.revision else { throw failure(.staleGeneration, request) }
            let candidate = try decode(window, for: selected)
            try checkTime(request)
            display = candidate
            displayContext = request.context
            settings = settings.selectingSource(request.source)
            focusedMatch = 0
            return view()
        } catch {
            let primary = redacted(error, request)
            if selection?.id == selected.id, !changing {
                await retireAfterRead()
            }
            throw primary
        }
    }

    public func close() async throws {
        if let closing {
            try await closing.value
            return
        }
        let opener = opening
        let pending = Task {
            opener?.cancel()
            _ = await opener?.result
            if opener != nil, retainedWatch != nil, let cleanupFailure { throw cleanupFailure }
            try await drainWatch()
        }
        closing = pending
        defer { closing = nil }
        try await pending.value
    }

    public func view() -> View {
        let lines = rendered(display?.lines ?? [])
        let matching = matches(in: lines)
        return View(settings: settings, lines: lines, matchingIndices: matching,
                    focusedMatch: matching.indices.contains(focusedMatch) ? matching[focusedMatch] : nil,
                    withheldLineCount: display?.withheld ?? 0, truncated: display?.truncated ?? false)
    }

    public func search(_ text: String) {
        guard text.utf8.prefix(SanitizedFileName.maximumUTF8Count + 1).count <= SanitizedFileName.maximumUTF8Count else {
            return
        }
        query = text
        focusedMatch = 0
    }

    public func moveMatch(forward: Bool) {
        let count = matches(in: rendered(display?.lines ?? [])).count
        guard count > 0 else { return }
        focusedMatch = (focusedMatch + (forward ? 1 : count - 1)) % count
    }

    public func setTimestamps(_ enabled: Bool) {
        settings = settings.settingShowTimestamp(enabled)
        focusedMatch = 0
    }

    public func adjustFont(larger: Bool) {
        settings = larger ? settings.increasingFontSize() : settings.decreasingFontSize()
    }

    public func copyVisible(_ indices: Set<Int>) async throws -> String {
        let (selected, snapshot, lines) = try visible(indices)
        let authority = try await admit(selected.request)
        try confirm(selected, snapshot, authority)
        return rendered(lines).joined(separator: "\n")
    }

    /// Issues an existing M17 export lease for the exact visible sanitized lines.
    /// Clipboard and destination dispatch remain in the composed presentation and handoff.
    public func exportVisible(_ indices: Set<Int>, request: DiagnosticExport, handoffID: UUID) async throws -> ExportLease {
        let (selected, snapshot, lines) = try visible(indices)
        let authority = try await admit(selected.request)
        try confirm(selected, snapshot, authority)
        guard request.context.scope == selected.request.context.scope,
              request.context.generations == selected.request.context.generations,
              request.context.configurationRevision == selected.request.context.configurationRevision,
              request.revision == snapshot.revision,
              request.categories == Set(lines.map(\.category)), lines.count <= request.maximumEntries else {
            throw failure(.staleGeneration, selected.request)
        }
        try request.validate(currentScope: authority.scope, currentGenerations: authority.generations,
                             wallClockNow: wallClock(), monotonicNow: clock.now())
        let bytes = Data(rendered(lines).joined(separator: "\n").utf8)
        guard UInt64(bytes.count) <= request.maximumBytes else { throw failure(.invalidInput, selected.request) }
        let lease: ExportLease
        do {
            lease = try await stage(request, handoffID, bytes)
        } catch {
            throw redacted(error, selected.request)
        }
        guard lease.handoffID == handoffID, lease.owner == .diagnostics,
              lease.operation == request.operation, lease.scope == request.context.scope,
              lease.generations == request.context.generations else {
            throw failure(.integrityFailure, selected.request)
        }
        do {
            let latest = try await admit(selected.request)
            try confirm(selected, snapshot, latest)
            try request.validate(lease: lease, handoffID: handoffID, currentScope: latest.scope,
                                 currentGenerations: latest.generations, wallClockNow: wallClock(), monotonicNow: clock.now())
            return lease
        } catch {
            let primary = redacted(error, selected.request)
            do {
                try await Task { [revoke] in try await revoke(lease) }.value
            } catch {
                cleanupFailure = redacted(error, selected.request, phase: .cleaning)
            }
            throw primary
        }
    }

    private func drainWatch() async throws {
        if let draining {
            try await draining.value
            return
        }
        guard let retired = retainedWatch ?? selection else { return }
        retainedWatch = retired
        selection = nil
        let pending = borrower
        readID = nil
        pending?.cancel()
        let drain = Task {
            try await retired.watch.cancelAndDrain()
            _ = await pending?.result
        }
        draining = drain
        defer { draining = nil }
        do {
            try await drain.value
            borrower = nil
            retainedWatch = nil
        } catch {
            let failure = redacted(error, retired.request, phase: .cleaning)
            cleanupFailure = failure
            throw failure
        }
    }

    private func retireAfterRead() async {
        // The primary result is classified separately. A failed drain retains the exact watch.
        try? await drainWatch()
    }

    private func admit(_ request: Request) async throws -> HealthDiagnostics.Authority {
        try checkTime(request)
        guard request.operation.operationID == request.context.operationID else {
            throw failure(.invalidInput, request)
        }
        try request.access.validate(action: .read, owner: .diagnostics, operation: request.operation,
            scope: request.context.scope, generations: request.context.generations, at: clock.now())
        let authority: HealthDiagnostics.Authority
        do {
            authority = try await current(request.context.scope)
        } catch {
            throw redacted(error, request)
        }
        try checkTime(request)
        guard authority.scope == request.context.scope,
              authority.generations == request.context.generations,
              authority.configurationRevision == request.context.configurationRevision else {
            throw failure(.staleGeneration, request)
        }
        return authority
    }

    private func checkTime(_ request: Request) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        let now = clock.now()
        guard !request.deadline.isExpired(at: now), !request.access.deadline.isExpired(at: now),
              !request.context.isExpired(at: wallClock()) else {
            throw failure(.deadlineExceeded, request)
        }
    }

    private func visible(_ indices: Set<Int>) throws -> (Selection, Display, [Line]) {
        guard let selected = selection else { throw failure(.unavailable, nil) }
        guard !changing, let display, display.selectionID == selected.id else {
            throw failure(.staleGeneration, selected.request)
        }
        guard !indices.isEmpty, indices.count <= display.lines.count,
              indices.allSatisfy(display.lines.indices.contains) else {
            throw failure(.invalidInput, selected.request)
        }
        return (selected, display, indices.sorted().map { display.lines[$0] })
    }

    private func confirm(_ selected: Selection, _ snapshot: Display, _ authority: HealthDiagnostics.Authority) throws {
        guard !changing, selection?.id == selected.id, display?.id == snapshot.id,
              authority.revision == snapshot.revision else {
            throw failure(.staleGeneration, selected.request)
        }
    }

    private func matches(in lines: [String]) -> [Int] {
        guard !query.isEmpty else { return [] }
        return lines.indices.filter { lines[$0].localizedCaseInsensitiveContains(query) }
    }

    private func rendered(_ lines: [Line]) -> [String] {
        guard settings.showTimestamp else { return lines.map(\.message) }
        let formatter = ISO8601DateFormatter()
        return lines.map { line in
            guard let time = line.timestamp else { return line.message }
            return "\(formatter.string(from: time)) \(line.message)"
        }
    }

    private func decode(_ window: Window, for selected: Selection) throws -> Display {
        let limit = DiagnosticExport.maximumEntries
        switch window.content {
        case .events(let events):
            guard events.count <= limit else { throw failure(.invalidInput, selected.request) }
            return Display(selectionID: selected.id, revision: window.revision, lines: events.map {
                Line(category: $0.category, code: $0.code, timestamp: $0.occurredAt)
            }, withheld: 0, truncated: false)
        case .text(let bytes, let prefixTruncated):
            guard bytes.count <= Self.maximumReadBytes else { throw failure(.invalidInput, selected.request) }
            let formatter = ISO8601DateFormatter()
            var lines: [Line] = []
            var nextRetained = 0
            var omitted = prefixTruncated
            var withheld = 0
            var dropFirst = prefixTruncated
            var start = bytes.startIndex
            for index in bytes.startIndex...bytes.endIndex {
                if index & 65_535 == 0 { try checkTime(selected.request) }
                guard index == bytes.endIndex || bytes[index] == 10 else { continue }
                if !dropFirst, start < index {
                    if let line = Self.sanitizedLine(bytes[start..<index], formatter: formatter) {
                        if lines.count == limit {
                            lines[nextRetained] = line
                            nextRetained = (nextRetained + 1) % limit
                            omitted = true
                        } else {
                            lines.append(line)
                        }
                    } else {
                        withheld += 1
                    }
                }
                dropFirst = false
                start = index + 1
            }
            if nextRetained > 0 {
                lines = Array(lines[nextRetained...] + lines[..<nextRetained])
            }
            return Display(selectionID: selected.id, revision: window.revision, lines: lines,
                           withheld: withheld, truncated: omitted)
        }
    }

    /// Only the closed P19 category/code grammar can become display, clipboard or export text.
    /// Unclassified lines count as withheld. Their original text never enters the view state.
    private static func sanitizedLine(_ bytes: Data, formatter: ISO8601DateFormatter) -> Line? {
        guard bytes.count <= 64, var text = String(data: bytes, encoding: .ascii) else { return nil }
        if text.last == "\r" { text.removeLast() }
        var parts = text.split(separator: " ", omittingEmptySubsequences: false)
        let timestamp: Date?
        if parts.count == 3 {
            guard let date = formatter.date(from: String(parts.removeFirst())) else { return nil }
            timestamp = date
        } else {
            timestamp = nil
        }
        guard parts.count == 2, let category = SanitizedEventCategory(rawValue: String(parts[0])),
              !parts[1].isEmpty, parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(parts[1]), let code = try? SanitizedEventCode(rawValue: number) else { return nil }
        return Line(category: category, code: code, timestamp: timestamp)
    }

    private func redacted(_ error: any Error, _ request: Request, phase: FailurePhase = .observing) -> Failure {
        if phase != .cleaning, Task.isCancelled || error is CancellationError {
            return failure(.cancelled, request, phase: phase)
        }
        if let source = error as? Failure {
            return Failure(classification: source.classification, operationID: request.operation.operationID,
                           attemptID: request.operation.attemptID, scope: request.context.scope)
        }
        return failure(.persistenceFailure, request, phase: phase)
    }

    private func failure(_ code: FailureCode, _ request: Request?, phase: FailurePhase = .observing) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .application,
            code: code, phase: phase, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: request?.operation.operationID, attemptID: request?.operation.attemptID,
            scope: request?.context.scope)
    }
}
