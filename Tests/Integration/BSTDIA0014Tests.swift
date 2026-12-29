import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0014Tests: XCTestCase {
    func testCopyFreezesReferencesAndSeparatelyReviewsExactPaste() async throws {
        let f = try PasteFixture()
        let workflow = f.workflow()
        let first = try f.source("private-source-A.txt")
        let second = try f.source("private-source-B", kind: .directory)
        let clipboard = try await f.copy([first, second], using: workflow)
        let review = try await f.prepare(clipboard, using: workflow)
        let request = try XCTUnwrap(review.request)
        XCTAssertEqual(clipboard.entries, [first, second])
        XCTAssertEqual(review.items.map(\.source), [first, second])
        XCTAssertEqual(request.expectedRevision, f.revision)
        XCTAssertEqual(request.context, f.destinationQuery.context)
        for (source, action) in zip(clipboard.entries, request.actions) {
            guard case .copyFile(_, let id, let revision, let to, let toRevision, let root, let owner, let name) = action else {
                return XCTFail("Expected an exact protected copy.")
            }
            XCTAssertEqual(id, source.reference.id)
            XCTAssertEqual(revision, source.reference.revision)
            XCTAssertEqual(to, f.destination.reference.id)
            XCTAssertEqual(toRevision, f.destination.reference.revision)
            XCTAssertEqual(root, source.reference.rootID)
            XCTAssertEqual(owner, source.reference.owner)
            XCTAssertEqual(name, source.name)
        }
        let service = PasteDiagnostics { request in try f.committed(request) }
        let receipt = try await workflow.paste(review, authorization: f.authorization(request), using: service)
        XCTAssertEqual(receipt.lastGoodRevision.rawValue, f.revision.rawValue + 1)
        XCTAssertEqual(receipt.results.map(\.actionID), request.actions.map(\.id))
        let requests = await service.requests
        XCTAssertEqual(requests, [request])
        for diagnostic in [String(describing: clipboard), String(reflecting: clipboard),
                           String(describing: review), String(reflecting: review), String(reflecting: review.items)] {
            XCTAssertFalse(diagnostic.contains("private-source"))
            XCTAssertFalse(diagnostic.contains(first.reference.id.uuidString))
        }
    }

    func testRepeatedConflictNamingAndCancelRemainingKeepEarlierCopies() async throws {
        let f = try PasteFixture()
        let free = try f.source("available")
        let first = try f.source("taken")
        let second = try f.source("also-taken")
        let alternate = try SanitizedFileName("alternate-taken")
        let agreed = try SanitizedFileName("agreed")
        let occupied = Set([first.name, second.name, alternate])
        let workflow = f.workflow(occupants: { _, _, names in
            var matches: [SanitizedFileName: UUID] = [:]
            for name in names where occupied.contains(name) { matches[name] = f.occupant }
            return matches
        })

        let clipboard = try await f.copy([first, free, second], using: workflow)
        let initial = try await f.prepare(clipboard, using: workflow)
        XCTAssertNil(initial.request)
        XCTAssertEqual(initial.items[0].state, .needsName(first.name))

        let existing = try await workflow.resolve(.rename(sourceID: first.reference.id, name: alternate), in: initial)
        XCTAssertNil(existing.request)
        XCTAssertEqual(existing.items[0].state, .needsName(alternate))
        let reserved = try await workflow.resolve(.rename(sourceID: first.reference.id, name: free.name), in: existing)
        XCTAssertEqual(reserved.items[0].state, .needsName(free.name))

        let named = try await workflow.resolve(.rename(sourceID: first.reference.id, name: agreed), in: reserved)
        XCTAssertNil(named.request)
        let final = try await workflow.resolve(.cancelRemaining, in: named)
        let request = try XCTUnwrap(final.request)
        XCTAssertEqual(f.names(request), [agreed, free.name])
        XCTAssertEqual(final.items[1].state, initial.items[1].state)
        XCTAssertEqual(final.items[2].state, .cancelled)
        XCTAssertEqual(clipboard.entries, [first, free, second])

        let service = PasteDiagnostics { try f.committed($0) }
        _ = try await workflow.paste(final, authorization: f.authorization(request), using: service)
        let requests = await service.requests
        XCTAssertEqual(requests, [request])
    }

    func testClipboardAppliesExistingSelectionBoundsAndRejectsDuplicateReferences() async throws {
        let f = try PasteFixture()
        let read = f.workflow()
        let source = try f.source("source")
        let maxEntries = try (1...MaintenanceRequest.maximumActions).map { try f.source("file-\($0)") }
        let clipboard = try await f.copy(maxEntries, using: read)
        XCTAssertEqual(clipboard.entries.count, MaintenanceRequest.maximumActions)
        await expect(.invalidInput, for: f.sourceQuery) { _ = try await f.copy([], using: read) }
        await expect(.invalidInput, for: f.sourceQuery) { _ = try await f.copy([source, source], using: read) }
        await expect(.invalidInput, for: f.sourceQuery) { _ = try await f.copy(maxEntries + [source], using: read) }
        XCTAssertThrowsError(try SanitizedFileName("nested/name")) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testExpiredClipboardRejectsPrepareAndPreviouslyReviewedPaste() async throws {
        let f = try PasteFixture()
        let workflow = f.workflow()
        let source = try f.source("source")
        let clipboard = try await f.copy([source], using: workflow)
        let priorReview = try await f.prepare(clipboard, using: workflow)
        let request = try XCTUnwrap(priorReview.request)
        let service = PasteDiagnostics { try f.committed($0) }
        f.clock.advance(to: f.sourceAccess.deadline.instant)
        await expect(.deadlineExceeded, for: f.destinationQuery) { _ = try await f.prepare(clipboard, using: workflow) }
        await expect(.deadlineExceeded, for: f.destinationQuery) {
            _ = try await workflow.paste(priorReview, authorization: f.authorization(request), using: service)
        }
        let requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testNoDispatchOnWrongScopeDestinationOrApprovalAndStaleAuthority() async throws {
        let f = try PasteFixture()
        let other = try PasteFixture()
        let state = PasteReadback(f.authority)
        let workflow = f.workflow(current: { _ in await state.authority })
        let clipboard = try await f.copy([f.source("source")], using: workflow)
        try await expectWrongDestination(f, clipboard: clipboard, workflow: workflow, other: other)

        let review = try await f.prepare(clipboard, using: workflow)
        let request = try XCTUnwrap(review.request)
        let service = PasteDiagnostics { try f.committed($0) }
        await expect(.invalidInput, for: f.destinationQuery) {
            _ = try await workflow.paste(review, authorization: f.authorization(request, useWrongActions: true), using: service)
        }
        await state.set(.init(scope: f.authority.scope, generations: .init(),
                              configurationRevision: f.authority.configurationRevision))
        await expect(.staleGeneration, for: f.destinationQuery) {
            _ = try await workflow.paste(review, authorization: f.authorization(request), using: service)
        }
        let requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testCancellationAfterLookupPreventsReviewAndBeforeDispatchPreventsOwnerCall() async throws {
        let f = try PasteFixture()
        let normal = f.workflow()
        let clipboard = try await f.copy([f.source("source")], using: normal)
        let lookup = f.workflow(occupants: { _, _, _ in
            await Task.yield()
            withUnsafeCurrentTask { $0?.cancel() }
            return [:]
        })
        let cancelLookup = Task {
            await expect(.cancelled, for: f.destinationQuery) { _ = try await f.prepare(clipboard, using: lookup) }
        }
        await cancelLookup.value

        let review = try await f.prepare(clipboard, using: normal)
        let request = try XCTUnwrap(review.request)
        let service = PasteDiagnostics { try f.committed($0) }
        let approval = try f.authorization(request)
        let cancelPaste = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await expect(.cancelled, for: f.destinationQuery) {
                _ = try await normal.paste(review, authorization: approval, using: service)
            }
        }
        await cancelPaste.value
        let requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testOwnerReportsDiskFullAndStaleSourceAlongsideEveryConfirmedCopy() async throws {
        let f = try PasteFixture()
        let read = f.workflow()
        let entries = try [f.source("ok"), f.source("disk-full"), f.source("source-removed")]
        let clipboard = try await f.copy(entries, using: read)
        let review = try await f.prepare(clipboard, using: read)
        let request = try XCTUnwrap(review.request)
        let owner = PasteDiagnostics { request in
            let failures = [f.failure(.persistenceFailure), f.failure(.staleGeneration)]
            let results = try [
                MaintenanceActionResult(actionID: request.actions[0].id, outcome: .committed(f.effect(), revision: .init(rawValue: 12))),
                MaintenanceActionResult(actionID: request.actions[1].id, outcome: .failed(failures[0])),
                MaintenanceActionResult(actionID: request.actions[2].id, outcome: .failed(failures[1]))
            ]
            return try MaintenanceReceipt(request: request, lastGoodRevision: .init(rawValue: 12), results: results)
        }
        let receipt = try await read.paste(review, authorization: f.authorization(request), using: owner)
        XCTAssertEqual(receipt.lastGoodRevision.rawValue, 12)
        XCTAssertEqual(receipt.results.map(\.actionID), request.actions.map(\.id))
        let failures = receipt.results.compactMap { result -> FailureCode? in
            guard case .failed(let failure) = result.outcome else { return nil }
            return failure.code
        }
        XCTAssertEqual(failures, [.persistenceFailure, .staleGeneration])
        let requests = await owner.requests
        XCTAssertEqual(requests, [request])
    }

    func testPartialCopyKeepsRecoveryIdentityAndLostReplyDoesNotRedispatch() async throws {
        let f = try PasteFixture()
        let workflow = f.workflow()
        let clipboard = try await f.copy([f.source("one")], using: workflow)
        let review = try await f.prepare(clipboard, using: workflow)
        let request = try XCTUnwrap(review.request)
        let effectID = EffectID(rawValue: UUID())
        let owner = PasteDiagnostics { request in
            let result = try MaintenanceActionResult(actionID: request.actions[0].id,
                outcome: .partial(f.failure(.partialEffect), recoveryEffectID: effectID))
            return try MaintenanceReceipt(request: request, lastGoodRevision: request.expectedRevision, results: [result])
        }
        let approval = try f.authorization(request)
        let receipt = try await workflow.paste(review, authorization: approval, using: owner)
        XCTAssertEqual(receipt.lastGoodRevision, request.expectedRevision)
        guard case .partial(_, let recoveryID) = receipt.results[0].outcome else { return XCTFail("Expected recovery identity.") }
        XCTAssertEqual(recoveryID, effectID)
        await expect(.userRejected, for: f.destinationQuery) {
            _ = try await workflow.paste(review, authorization: approval, using: owner)
        }
        let submissions = await owner.requests
        XCTAssertEqual(submissions, [request])

        let replyLost = PasteDiagnostics { _ in throw PasteTestError.privateSentinel }
        await expect(.unknownOutcome, for: f.destinationQuery) {
            _ = try await workflow.paste(review, authorization: approval, using: replyLost)
        }
        let lostRequests = await replyLost.requests
        XCTAssertEqual(lostRequests, [request])
    }

    func testUnexpectedOccupancyResultAndAllCancelledCannotProduceRequests() async throws {
        let f = try PasteFixture()
        let source = try f.source("occupied")
        let unknown = try SanitizedFileName("private-unrequested")
        let wrong = f.workflow(occupants: { _, _, _ in [unknown: f.occupant] })
        let clipboard = try await f.copy([source], using: wrong)
        await expect(.integrityFailure, for: f.destinationQuery) { _ = try await f.prepare(clipboard, using: wrong) }

        let occupied = f.workflow(occupants: { _, _, _ in [source.name: f.occupant] })
        let review = try await f.prepare(clipboard, using: occupied)
        let cancelled = try await occupied.resolve(.cancelRemaining, in: review)
        XCTAssertNil(review.request)
        XCTAssertNil(cancelled.request)
        XCTAssertEqual(cancelled.items[0].state, .cancelled)
    }

    private func expectWrongDestination(_ f: PasteFixture, clipboard: StorageExplorerCopyAndPaste.Clipboard,
                                        workflow: StorageExplorerCopyAndPaste, other: PasteFixture) async throws {
        let wrong = try f.source("file")
        await expect(.invalidInput, for: f.destinationQuery) {
            _ = try await workflow.preparePaste(clipboard, into: wrong, in: f.destinationQuery,
                capability: f.destinationAccess, expectedRevision: f.revision)
        }
        await expect(.staleGeneration, for: other.destinationQuery) {
            _ = try await other.prepare(clipboard, using: workflow)
        }
    }

    private func expect(_ code: FailureCode, for query: ExplorerQuery, _ tryWork: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await tryWork()
            XCTFail("Expected rejection.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let operationID = failure.operationID { XCTAssertEqual(operationID, query.operation.operationID) }
            if code == .unknownOutcome { XCTAssertEqual(failure.recoveryAction, .reconcileEffect) }
            XCTAssertFalse(String(describing: failure).contains("privateSentinel"))
            XCTAssertFalse(String(reflecting: failure).contains("private-unrequested"))
        } catch {
            XCTFail("Expected a typed Failure.", file: file, line: line)
        }
    }
}

private struct PasteFixture: Sendable {
    let sourceQuery: ExplorerQuery
    let destinationQuery: ExplorerQuery
    let sourceAccess: FileScope
    let destinationAccess: FileScope
    let destination: ExplorerEntry
    let revision = DiagnosticRevision(rawValue: 11)
    let occupant = UUID()
    let clock = PasteClock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        let account = AccountID(UUID())
        let scope = try Scope(installationID: InstallationID(UUID()), accountID: account)
        let generations = ContextGenerations(account: .init(rawValue: 2), session: .init(rawValue: 4))
        let source = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let paste = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let readContext = try FrozenContext(operationID: source.operationID, scope: scope,
            configurationRevision: .init(rawValue: 7), generations: generations, deadline: .init(instant: wall.addingTimeInterval(30)),
            interactionPolicy: .foreground)
        let pasteContext = try FrozenContext(operationID: paste.operationID, scope: scope,
            configurationRevision: .init(rawValue: 7), generations: generations, deadline: .init(instant: wall.addingTimeInterval(30)),
            interactionPolicy: .foreground)
        let root = UUID()
        sourceQuery = try ExplorerQuery(operation: source, context: readContext, owner: .artifacts, rootID: root,
            parentID: UUID(), maximumEntries: 100, deadline: .init(instant: .init(uptimeNanoseconds: 80)))
        destination = try Self.entry("private-destination", kind: .directory, revision: 17, query: sourceQuery)
        destinationQuery = try ExplorerQuery(operation: paste, context: pasteContext, owner: .artifacts, rootID: root,
            parentID: destination.reference.id, maximumEntries: 100, deadline: .init(instant: .init(uptimeNanoseconds: 300)))
        sourceAccess = try FileScope(rootID: root, owner: .artifacts, operation: source, scope: scope, generations: generations,
            allowedActions: [.enumerate], deadline: .init(instant: .init(uptimeNanoseconds: 40)))
        destinationAccess = try FileScope(rootID: root, owner: .artifacts, operation: paste, scope: scope, generations: generations,
            allowedActions: [.enumerate], deadline: destinationQuery.deadline)
    }

    var authority: StorageExplorerAndExport.Authority {
        .init(scope: destinationQuery.context.scope, generations: destinationQuery.context.generations,
              configurationRevision: destinationQuery.context.configurationRevision)
    }

    func workflow(current: StorageExplorerAndExport.Current? = nil,
                  occupants: @escaping StorageExplorerRenaming.Occupants = { _, _, _ in [:] }) -> StorageExplorerCopyAndPaste {
        .init(current: current ?? { @Sendable _ in authority }, occupants: occupants, clock: clock, wallClock: { wall })
    }

    func source(_ name: String, kind: ExplorerEntryKind = .file) throws -> ExplorerEntry {
        try Self.entry(name, kind: kind, revision: 6, query: sourceQuery)
    }

    private static func entry(_ name: String, kind: ExplorerEntryKind, revision: UInt64,
                              query: ExplorerQuery) throws -> ExplorerEntry {
        let reference = try ProtectedFileReference(id: UUID(), rootID: query.rootID, owner: query.owner,
            operation: query.operation, scope: query.context.scope, generations: query.context.generations,
            digest: SHA256Digest(bytes: Data(repeating: 3, count: 32)), byteCount: 1, revision: revision)
        return try ExplorerEntry(reference: reference, parentID: query.parentID, name: SanitizedFileName(name), kind: kind, for: query)
    }

    func copy(_ entries: [ExplorerEntry], using workflow: StorageExplorerCopyAndPaste) async throws -> StorageExplorerCopyAndPaste.Clipboard {
        try await workflow.copy(entries, in: sourceQuery, capability: sourceAccess)
    }

    func prepare(_ clipboard: StorageExplorerCopyAndPaste.Clipboard, using workflow: StorageExplorerCopyAndPaste)
        async throws -> StorageExplorerCopyAndPaste.Review {
        try await workflow.preparePaste(clipboard, into: destination, in: destinationQuery,
                                       capability: destinationAccess, expectedRevision: revision)
    }

    func names(_ request: MaintenanceRequest) -> [SanitizedFileName] {
        request.actions.compactMap {
            guard case .copyFile(_, _, _, _, _, _, _, let name) = $0 else { return nil }
            return name
        }
    }

    func authorization(_ request: MaintenanceRequest, useWrongActions: Bool = false) throws -> MaintenanceAuthorization {
        let operation = destinationQuery.operation
        let context = destinationQuery.context
        let decision = try DecisionRequest(id: .init(rawValue: UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: context.generations, deadline: destinationQuery.deadline,
            choices: [.approve, .reject])
        let files = try FileScope(rootID: destinationQuery.rootID, owner: destinationQuery.owner, operation: operation,
                                  scope: context.scope, generations: context.generations, allowedActions: [.copy],
                                  deadline: destinationQuery.deadline)
        return try MaintenanceAuthorization(operation: operation, context: context, authority: request.authority,
            authorizedActionIDs: useWrongActions ? [.init(rawValue: UUID())] : Set(request.actions.map(\.id)),
            decisionRequest: decision, answer: .init(requestID: decision.id, operationID: operation.operationID,
                attemptID: operation.attemptID, generations: context.generations, choice: .approve), fileScope: files)
    }

    func effect() -> EffectReceipt {
        .init(operationID: destinationQuery.operation.operationID, effectID: .init(rawValue: UUID()),
            scope: destinationQuery.context.scope, generations: destinationQuery.context.generations,
            subjectIDs: [.operation(destinationQuery.operation.operationID)], recordedAt: wall,
            certainty: .confirmed, evidence: .init(level: .independentlyObserved))
    }

    func committed(_ request: MaintenanceRequest) throws -> MaintenanceReceipt {
        let revision = DiagnosticRevision(rawValue: request.expectedRevision.rawValue + 1)
        return try MaintenanceReceipt(request: request, lastGoodRevision: revision, results: request.actions.map {
            try MaintenanceActionResult(actionID: $0.id, outcome: .committed(effect(), revision: revision))
        })
    }

    func failure(_ code: FailureCode) -> Failure {
        let partial = code == .partialEffect
        return Failure(classification: .init(domain: .persistence, code: code, phase: .committing,
            retry: partial ? .afterReconciliation : .never, effectCertainty: partial ? .partial : .unavailable,
            recoveryAction: partial ? .reconcileEffect : .none), operationID: destinationQuery.operation.operationID,
            attemptID: destinationQuery.operation.attemptID, scope: destinationQuery.context.scope)
    }
}

private actor PasteDiagnostics: DiagnosticsPort {
    private let write: @Sendable (MaintenanceRequest) throws -> MaintenanceReceipt
    private(set) var requests: [MaintenanceRequest] = []

    init(_ write: @escaping @Sendable (MaintenanceRequest) throws -> MaintenanceReceipt) {
        self.write = write
    }

    func maintain(_ request: MaintenanceRequest, authorization: MaintenanceAuthorization) async throws -> MaintenanceReceipt {
        guard !requests.contains(where: { $0.operation == request.operation }) else {
            throw Failure(classification: .init(domain: .authorization, code: .userRejected, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), operationID: request.operation.operationID,
                attemptID: request.operation.attemptID, scope: request.context.scope)
        }
        requests.append(request)
        return try write(request)
    }

    func record(_ event: SanitizedEvent) async throws { throw PasteTestError.privateSentinel }
    func health(_ scope: HealthScope) async throws -> HealthReport { throw PasteTestError.privateSentinel }
    func export(_ request: DiagnosticExport) async throws -> ExportLease { throw PasteTestError.privateSentinel }
    func inspectFiles(_ request: ExplorerQuery, capability: FileScope) async throws -> [ExplorerEntry] {
        throw PasteTestError.privateSentinel
    }
}

private actor PasteReadback {
    private(set) var authority: StorageExplorerAndExport.Authority
    init(_ authority: StorageExplorerAndExport.Authority) { self.authority = authority }
    func set(_ authority: StorageExplorerAndExport.Authority) { self.authority = authority }
}

private final class PasteClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 5)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance(to next: MonotonicInstant) { lock.withLock { instant = next } }
}

private enum PasteTestError: Error { case privateSentinel }
