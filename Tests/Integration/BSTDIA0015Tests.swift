import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0015Tests: XCTestCase {
    func testConsoleAndWidgetSelectionKeepsSessionOnlyControlsAndVisibleOrder() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        let request = try f.request()
        let entries = try [12, 21, 13].map {
            try SanitizedEvent(category: $0 == 21 ? .storage : .operation,
                code: .init(rawValue: UInt16($0)), correlation: request.operation, occurredAt: f.wall)
        }
        await f.reader.enqueue(.init(revision: f.revision, content: .events(entries)))
        try await viewer.select(request)
        let first = try await viewer.next()
        XCTAssertEqual(first?.lines, ["operation 12", "storage 21", "operation 13"])
        XCTAssertEqual(first?.settings, ConsoleLogSessionSettings())
        await viewer.search("OPERATION")
        let matched = await viewer.view()
        XCTAssertEqual(matched.matchingIndices, [0, 2])
        XCTAssertEqual(matched.focusedMatch, 0)
        await viewer.moveMatch(forward: false)
        let wrapped = await viewer.view()
        XCTAssertEqual(wrapped.focusedMatch, 2)
        await viewer.moveMatch(forward: true)
        let advanced = await viewer.view()
        XCTAssertEqual(advanced.focusedMatch, 0)
        let copy = try await viewer.copyVisible([2, 0])
        XCTAssertEqual(copy, "operation 12\noperation 13")
        await viewer.setTimestamps(true)
        for _ in 0..<32 { await viewer.adjustFont(larger: true) }

        let widget = try f.request(source: .widget)
        await f.reader.enqueue(f.text("health 3"))
        try await viewer.select(widget)
        let next = try await viewer.next()
        XCTAssertEqual(next?.settings.activeSource, .widget)
        XCTAssertEqual(next?.settings.fontSize, 30)
        XCTAssertEqual(next?.settings.showTimestamp, true)
        XCTAssertEqual(next?.lines, ["health 3"])
        XCTAssertEqual(ConsoleLogSessionSettings().fontSize, 12)
        try await viewer.close()
    }

    func testImportedTailKeepsOrderAndOnlyCopiesAllowlistedMetadata() async throws {
        let f = try LogAnalysisFixture()
        let request = try f.importRequest()
        let viewer = f.viewer()
        let data = "operation 455\nstorage 1\r\n\(f.secret)\n2027-01-15T08:00:00Z health 7\noperation 00018"
        await f.reader.enqueue(f.text(data, prefixTruncated: true))
        try await viewer.select(request)
        await viewer.setTimestamps(true)
        let first = try await viewer.next()
        XCTAssertEqual(first?.lines, ["storage 1", "2027-01-15T08:00:00Z health 7", "operation 18"])
        XCTAssertEqual(first?.withheldLineCount, 1)
        XCTAssertEqual(first?.truncated, true)
        let copy = try await viewer.copyVisible([1, 0])
        XCTAssertEqual(copy, "storage 1\n2027-01-15T08:00:00Z health 7")
        XCTAssertFalse(copy.contains("455"))
        for value in [String(reflecting: first), String(reflecting: request), String(reflecting: f.text(data))] {
            XCTAssertFalse(value.contains(f.secret))
            XCTAssertFalse(value.contains("LOGPRV7783"))
        }

        let limit = DiagnosticExport.maximumEntries
        let repeated = (1...limit + 4).map { "operation \($0)" }.joined(separator: "\n")
        await f.reader.enqueue(f.text(repeated))
        let bounded = try await viewer.next()
        XCTAssertEqual(bounded?.lines.count, limit)
        XCTAssertEqual(bounded?.lines.first, "operation 5")
        XCTAssertEqual(bounded?.lines.last, "operation \(limit + 4)")
        XCTAssertEqual(bounded?.truncated, true)
        try await viewer.close()
    }

    func testDeniedScopeOwnerAndDeadlineNeverOpenAnImportedWatch() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        let forged = try f.importRequest(owner: .pairing)
        await expect(.invalidInput, secret: f.secret) { try await viewer.select(forged) }
        let other = try Scope(installationID: .init(UUID()), accountID: f.scope.accountID, teamID: f.scope.teamID)
        let foreign = try f.importRequest(scope: other)
        await expect(.staleGeneration, secret: f.secret) { try await viewer.select(foreign) }
        let wrongRoot = try f.importRequest(root: UUID())
        await expect(.userRejected, secret: f.secret) { try await viewer.select(wrongRoot) }
        let expired = try f.request(deadline: .init(instant: f.clock.now()))
        await expect(.deadlineExceeded, secret: f.secret) { try await viewer.select(expired) }
        let history = await f.reader.history
        XCTAssertTrue(history.isEmpty)
    }

    func testStaleGenerationAfterReadDiscardsTheWindowAndDrains() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        try await viewer.select(f.importRequest())
        await f.reader.holdNext()
        let read = Task { try await viewer.next() }
        await f.reader.waitForRead()
        await f.reader.setAuthority(.init(scope: f.scope,
            generations: .init(account: .init(rawValue: 9)), configurationRevision: f.configuration, revision: f.revision))
        await f.reader.deliver(f.text("health 78"))
        await expect(.staleGeneration, secret: f.secret) { _ = try await read.value }
        let view = await viewer.view()
        let history = await f.reader.history
        XCTAssertTrue(view.lines.isEmpty)
        XCTAssertEqual(history, ["open imported", "borrow imported", "release imported"])
    }

    func testCancelledReadAndExpiredCallbackCannotPublish() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        let request = try f.importRequest()
        try await viewer.select(request)
        await f.reader.holdNext()
        let read = Task { try await viewer.next() }
        await f.reader.waitForRead()
        read.cancel()
        await f.reader.deliver(f.text("operation 9"))
        await expect(.cancelled, secret: f.secret) { _ = try await read.value }
        let cancelled = await viewer.view()
        XCTAssertTrue(cancelled.lines.isEmpty)

        try await viewer.select(request)
        await f.reader.holdNext()
        let delayed = Task { try await viewer.next() }
        await f.reader.waitForRead()
        f.clock.advance(to: request.deadline.instant)
        await f.reader.deliver(f.text("operation 10"))
        await expect(.deadlineExceeded, secret: f.secret) { _ = try await delayed.value }
        let expired = await viewer.view()
        XCTAssertTrue(expired.lines.isEmpty)
        let released = await f.reader.history.filter { $0 == "release imported" }
        XCTAssertEqual(released.count, 2)
    }

    func testSourceSwitchWakesAndDrainsBorrowerBeforeOpeningReplacement() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        try await viewer.select(f.importRequest())
        await f.reader.holdNext()
        let pending = Task { try await viewer.next() }
        await f.reader.waitForRead()
        await f.reader.enqueue(f.text("storage 5"))
        try await viewer.select(f.request(source: .widget))
        await expect(.staleGeneration, secret: f.secret) { _ = try await pending.value }
        let widget = try await viewer.next()
        XCTAssertEqual(widget?.lines, ["storage 5"])
        let history = await f.reader.history
        XCTAssertEqual(history, ["open imported", "borrow imported", "cancel imported", "release imported",
                                 "open widget", "borrow widget"])
        try await viewer.close()
    }

    func testHugeInputAndFailedDrainRetainLastGoodAndBlockReplacementUntilClose() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        let request = try f.importRequest()
        await f.reader.enqueue(f.text("storage 7"))
        try await viewer.select(request)
        _ = try await viewer.next()
        await f.reader.enqueue(.init(revision: f.revision,
            content: .text(Data(repeating: 120, count: ConsoleAndWidgetLogAnalysis.maximumReadBytes + 1), prefixTruncated: false)))
        await f.reader.failNextDrain()
        await expect(.invalidInput, secret: f.secret) { _ = try await viewer.next() }
        let cleanup = await viewer.cleanupFailure
        XCTAssertEqual(cleanup?.code, .persistenceFailure)
        XCTAssertFalse(String(reflecting: cleanup).contains(f.secret))
        let last = await viewer.view()
        XCTAssertEqual(last.lines, ["storage 7"])
        await expect(.unavailable, secret: f.secret) { try await viewer.select(f.request(source: .widget)) }
        try await viewer.close()
        try await viewer.select(f.request(source: .widget))
        try await viewer.close()
    }

    func testExportLeasesBindTheExactSanitizedSelectionAndRevokeOnRevisionDrift() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        await f.reader.enqueue(f.text("health 7\n\(f.secret)\nstorage 8"))
        try await viewer.select(f.importRequest())
        _ = try await viewer.next()
        let handoff = UUID()
        let req = try f.export()
        await expect(.invalidInput, secret: f.secret) { _ = try await viewer.copyVisible([3]) }
        await expect(.staleGeneration, secret: f.secret) {
            _ = try await viewer.exportVisible([0, 1], request: req, handoffID: handoff)
        }
        let lease = try await viewer.exportVisible([0], request: req, handoffID: handoff)
        XCTAssertEqual(lease.handoffID, handoff)
        XCTAssertEqual(lease.mode, .sanitized)
        let transfers = await f.reader.exports
        XCTAssertEqual(transfers, ["health 7"])

        await f.reader.driftAfterStaging()
        await expect(.staleGeneration, secret: f.secret) {
            _ = try await viewer.exportVisible([0], request: req, handoffID: UUID())
        }
        let revoked = await f.reader.revoked
        XCTAssertEqual(revoked.count, 1)
        XCTAssertNotEqual(revoked.first, lease.id)
        try await viewer.close()
    }

    func testSecondReadCannotBorrowOrDrainThePendingWatcher() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        try await viewer.select(f.importRequest())
        await f.reader.holdNext()
        let first = Task { try await viewer.next() }
        await f.reader.waitForRead()
        let second = try await viewer.next()
        XCTAssertNil(second)
        await f.reader.deliver(f.text("health 17"))
        let result = try await first.value
        XCTAssertEqual(result?.lines, ["health 17"])
        let history = await f.reader.history
        XCTAssertEqual(history, ["open imported", "borrow imported"])
        try await viewer.close()
    }

    func testCloseCancelsPendingOpenAndDrainsItsLateWatcher() async throws {
        let f = try LogAnalysisFixture()
        let viewer = f.viewer()
        let cancelled = expectation(description: "The selecting watch is cancelled")
        await f.reader.holdOpen { cancelled.fulfill() }
        let request = try f.importRequest()
        let selection = Task { try await viewer.select(request) }
        await f.reader.waitForOpen()
        let closing = Task { try await viewer.close() }
        await fulfillment(of: [cancelled], timeout: 5)
        await f.reader.allowOpenToReturn()
        await expect(.cancelled, secret: f.secret) { try await selection.value }
        try await closing.value
        let history = await f.reader.history
        XCTAssertEqual(history, ["open imported", "release imported"])
        let unused = try await viewer.next()
        XCTAssertNil(unused)
        try await viewer.close()
    }

    private func expect(_ code: FailureCode, secret: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a typed log failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertFalse(String(describing: failure).contains(secret))
            XCTAssertFalse(String(reflecting: failure).contains("LOGPRV7783"))
        } catch {
            XCTFail("Expected a redacted Failure")
        }
    }

}

private final class LogAnalysisClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time = MonotonicInstant(uptimeNanoseconds: 100)
    func now() -> MonotonicInstant { lock.withLock { time } }
    func advance(to next: MonotonicInstant) { lock.withLock { time = next } }
}

private struct LogAnalysisFixture: Sendable {
    typealias Flow = ConsoleAndWidgetLogAnalysis

    let root = UUID()
    let secret = "PRIVATE_LOG_FIXTURE_A8B1"
    let clock = LogAnalysisClock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let scope: Scope
    let generations = ContextGenerations(account: .init(rawValue: 2), team: .init(rawValue: 3))
    let configuration = ConfigurationRevision(rawValue: 3)
    let revision = DiagnosticRevision(rawValue: 6)
    let reader: LogFixtureReader
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000))

    init() throws {
        scope = try Scope(installationID: .init(UUID()), accountID: .init(UUID()), teamID: .init("LOGPRV7783"))
        reader = LogFixtureReader(authority: .init(scope: scope, generations: generations,
            configurationRevision: configuration, revision: revision), root: root, clock: clock)
    }

    func request(source: ConsoleLogSource = .console, owner: ProtectedValueOwner = .diagnostics,
                 scope specializedScope: Scope? = nil, root selectedRoot: UUID? = nil,
                 deadline requestedTimeout: MonotonicDeadline? = nil) throws -> Flow.Request {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let scope = specializedScope ?? self.scope
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: configuration, generations: generations,
            deadline: .init(instant: wall.addingTimeInterval(60)), interactionPolicy: .backgroundReadOnly)
        let capability = try FileScope(rootID: selectedRoot ?? root, owner: owner, operation: operation, scope: scope,
            generations: generations, allowedActions: [.read], deadline: deadline)
        return .init(operation: operation, context: context, source: source,
                     access: capability, deadline: requestedTimeout ?? deadline)
    }

    func importRequest(owner: ProtectedValueOwner = .diagnostics, scope: Scope? = nil, root: UUID? = nil) throws -> Flow.Request {
        let ref = try ImportedLogFileReference(url: URL(fileURLWithPath: "/private/\(secret)/import.log"))
        return try request(source: .imported(url: ref), owner: owner, scope: scope, root: root)
    }

    func viewer() -> Flow {
        Flow(current: { _ in await reader.authority }, open: { try await reader.open($0, limit: $1) },
             stage: { try await reader.stage($0, handoff: $1, bytes: $2) },
             revoke: { await reader.revoke($0) }, clock: clock, wallClock: { wall })
    }

    func text(_ text: String, prefixTruncated: Bool = false) -> Flow.Window {
        .init(revision: revision, content: .text(Data(text.utf8), prefixTruncated: prefixTruncated))
    }

    func export() throws -> DiagnosticExport {
        let request = try request()
        let protection = ExportProtection(owner: .diagnostics, purpose: .diagnosticsExport, recipientID: UUID(),
            destination: .documentPicker, format: .diagnosticsArchive, mode: .sanitized, explicitConsent: true,
            requiresPassphrase: false, passphrase: nil)
        return try DiagnosticExport(operation: request.operation, context: request.context, revision: revision,
            categories: [.health], maximumEntries: 4, maximumBytes: 128, protection: protection, deadline: deadline)
    }
}

private actor LogFixtureReader {
    typealias Flow = ConsoleAndWidgetLogAnalysis

    private(set) var authority: HealthDiagnostics.Authority
    private(set) var history: [String] = []
    private(set) var exports: [String] = []
    private(set) var revoked: [UUID] = []
    private let root: UUID
    private let clock: LogAnalysisClock
    private var frames: [Flow.Window] = []
    private var hold = false
    private var failDrain = false
    private var staleAfterStage = false
    private var pending: CheckedContinuation<Flow.Window?, Never>?
    private var readStarted: CheckedContinuation<Void, Never>?
    private var openingCancelled: (@Sendable () -> Void)?
    private var openPermit: CheckedContinuation<Void, Never>?
    private var openStarted: CheckedContinuation<Void, Never>?

    init(authority: HealthDiagnostics.Authority, root: UUID, clock: LogAnalysisClock) {
        self.authority = authority
        self.root = root
        self.clock = clock
    }

    func setAuthority(_ value: HealthDiagnostics.Authority) { authority = value }
    func enqueue(_ frame: Flow.Window) { frames.append(frame) }
    func holdNext() { hold = true }
    func failNextDrain() { failDrain = true }
    func driftAfterStaging() { staleAfterStage = true }

    func holdOpen(onCancel: @escaping @Sendable () -> Void) { openingCancelled = onCancel }

    func waitForOpen() async {
        if openPermit == nil { await withCheckedContinuation { openStarted = $0 } }
    }

    func allowOpenToReturn() {
        let waiting = openPermit
        openPermit = nil
        waiting?.resume()
    }

    func open(_ request: Flow.Request, limit: Int) async throws -> Flow.Watch {
        if let onCancel = openingCancelled {
            openingCancelled = nil
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter in
                    openPermit = waiter
                    openStarted?.resume()
                    openStarted = nil
                }
            } onCancel: {
                onCancel()
            }
        }
        guard limit == Flow.maximumReadBytes, request.access.rootID == root else {
            throw Failure(classification: .init(domain: .security, code: .userRejected, phase: .acquiring,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        }
        let name: String
        switch request.source {
        case .console: name = "console"
        case .widget: name = "widget"
        case .imported: name = "imported"
        }
        history.append("open \(name)")
        return Flow.Watch(next: { await self.next(name) }, cancelAndDrain: { try await self.close(name) })
    }

    func next(_ name: String) async -> Flow.Window? {
        history.append("borrow \(name)")
        if hold {
            hold = false
            return await withCheckedContinuation { waiter in
                pending = waiter
                readStarted?.resume()
                readStarted = nil
            }
        }
        return frames.isEmpty ? nil : frames.removeFirst()
    }

    func waitForRead() async {
        if pending == nil { await withCheckedContinuation { readStarted = $0 } }
    }

    func deliver(_ window: Flow.Window?) {
        let waiting = pending
        pending = nil
        waiting?.resume(returning: window)
    }

    func close(_ name: String) throws {
        if failDrain {
            failDrain = false
            throw CocoaError(.fileReadNoPermission)
        }
        if pending != nil {
            history.append("cancel \(name)")
            deliver(nil)
        }
        history.append("release \(name)")
    }

    func stage(_ request: DiagnosticExport, handoff: UUID, bytes: Data) throws -> ExportLease {
        exports.append(String(decoding: bytes, as: UTF8.self))
        if staleAfterStage {
            authority = .init(scope: authority.scope, generations: authority.generations,
                configurationRevision: authority.configurationRevision, revision: .init(rawValue: 7))
        }
        return try ExportLease(id: UUID(), stagedOutputID: UUID(), rootID: root, handoffID: handoff,
            owner: .diagnostics, protection: request.protection, operation: request.operation,
            scope: request.context.scope, generations: request.context.generations, deadline: request.deadline,
            issuedAt: clock.now())
    }

    func revoke(_ lease: ExportLease) { revoked.append(lease.id) }
}
