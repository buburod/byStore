import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0013Tests: XCTestCase {
    func testSingleRenameTrimsInputAndRejectsUnsafeLeafNames() async throws {
        let f = try RenameFixture()
        let original = try f.entry("report.txt")
        let renaming = f.workflow()
        let review = try await f.prepare(renaming, [original], name: " \tRenamed.md\n")
        let request = try XCTUnwrap(review.request)
        XCTAssertEqual(f.names(request), ["Renamed.md"])
        XCTAssertTrue(review.issues.isEmpty)
        for invalid in ["", " \t\n", "..", ".", "folder/escape", "folder\\escape", "name\u{0001}",
                        String(repeating: "é", count: 128)] {
            await expect(.invalidInput) { _ = try await f.prepare(renaming, [original], name: invalid) }
        }
    }

    func testBulkPreservesExtensionsAndReportsConflictsOutsideTheSelectedPageInOrder() async throws {
        let f = try RenameFixture()
        let selection = try [f.entry("app.IPA"), f.entry("notes", kind: .directory), f.entry("backup.tar.gz")]
        let first = try SanitizedFileName("Batch_1.IPA")
        let last = try SanitizedFileName("Batch_3.gz")
        let otherEntries = [first: UUID(), last: UUID()]
        let renaming = f.workflow(occupants: { query, capability, names in
            XCTAssertEqual(query, f.query)
            XCTAssertEqual(capability, f.listScope)
            XCTAssertEqual(names.map(\.value), ["Batch_1.IPA", "Batch_2", "Batch_3.gz"])
            return otherEntries
        })
        let review = try await f.prepare(renaming, selection, name: " Batch ")
        XCTAssertEqual(f.names(try XCTUnwrap(review.request)), ["Batch_2"])
        XCTAssertEqual(review.issues.map(\.fileID), [selection[0].reference.id, selection[2].reference.id])
        XCTAssertEqual(review.issues.map(\.destinationName), [first, last])
        XCTAssertEqual(review.issues.map(\.reason), [.occupied, .occupied])
    }

    func testUnchangedNamesAndGeneratedNamesOverTheUTF8LimitHaveNoMaintenanceRequest() async throws {
        let f = try RenameFixture()
        let original = try f.entry("same.txt")
        let other = try f.entry("other")
        let noLookup = f.workflow(occupants: { _, _, _ in
            XCTFail("No eligible target names should be sent to the owner.")
            return [:]
        })
        let unchanged = try await f.prepare(noLookup, [original], name: "  same.txt ")
        XCTAssertNil(unchanged.request)
        XCTAssertEqual(unchanged.issues.map(\.reason), [.unchanged])

        let exactLimit = String(repeating: "é", count: 127) + "a"
        let single = try await f.prepare(f.workflow(), [original], name: exactLimit)
        XCTAssertEqual(f.names(try XCTUnwrap(single.request)), [exactLimit])
        let bulk = try await f.prepare(noLookup, [original, other], name: exactLimit)
        XCTAssertNil(bulk.request)
        XCTAssertEqual(bulk.issues.map(\.reason), [.nameTooLong, .nameTooLong])
    }

    func testForeignRootsAndUnexpectedOccupancyAreRejectedAndSameItemCanChangeCase() async throws {
        let f = try RenameFixture()
        let otherQuery = try ExplorerQuery(operation: f.query.operation, context: f.query.context, owner: f.query.owner,
                                            rootID: UUID(), maximumEntries: 30, deadline: f.deadline)
        let foreign = try f.entry("outside.txt", query: otherQuery)
        await expect(.staleGeneration) { _ = try await f.prepare(f.workflow(), [foreign], name: "inside.txt") }

        let original = try f.entry("Case.txt")
        let unexpected = try SanitizedFileName("unrequested")
        await expect(.integrityFailure) {
            _ = try await f.prepare(f.workflow(occupants: { _, _, _ in [unexpected: UUID()] }),
                                    [original], name: "case.txt")
        }
        let sameFile = f.workflow(occupants: { _, _, names in [names[0]: original.reference.id] })
        let review = try await f.prepare(sameFile, [original], name: "case.txt")
        XCTAssertEqual(f.names(try XCTUnwrap(review.request)), ["case.txt"])
    }

    func testExpiryAndGenerationChangesDuringNameReadPreventReview() async throws {
        let f = try RenameFixture()
        let original = try f.entry("old.txt")
        let active = RenameAuthorityState(f.authority())
        let stale = f.workflow(current: { _ in await active.current }, occupants: { _, _, _ in
            await active.set(f.authority(revision: 2))
            return [:]
        })
        await expect(.staleGeneration) { _ = try await f.prepare(stale, [original], name: "new.txt") }
        let cancelled = f.workflow(occupants: { _, _, _ in throw CancellationError() })
        await expect(.cancelled) { _ = try await f.prepare(cancelled, [original], name: "new.txt") }
        let expired = f.workflow(occupants: { _, _, _ in f.clock.expire(); return [:] })
        await expect(.deadlineExceeded) { _ = try await f.prepare(expired, [original], name: "new.txt") }
    }

    func testApplySubmitsTheExactReviewAndPreservesAConflictAfterOneConfirmedRename() async throws {
        let f = try RenameFixture()
        let selected = try [f.entry("photo.png"), f.entry("caption.txt")]
        let renaming = f.workflow()
        let review = try await f.prepare(renaming, selected, name: "Travel")
        let request = try XCTUnwrap(review.request)
        let owner = RenameDiagnosticsProbe { received, _ in
            let first = try MaintenanceActionResult(actionID: received.actions[0].id,
                outcome: .committed(f.effect(), revision: .init(rawValue: 6)))
            let second = try MaintenanceActionResult(actionID: received.actions[1].id,
                outcome: .failed(f.failure(.conflictingIdentity)))
            return try MaintenanceReceipt(request: received, lastGoodRevision: .init(rawValue: 6), results: [first, second])
        }

        await expect(.invalidInput) {
            _ = try await renaming.apply(review, authorization: f.authorization(request, useWrongIDs: true), using: owner)
        }
        let receipt = try await renaming.apply(review, authorization: f.authorization(request), using: owner)
        XCTAssertEqual(receipt.lastGoodRevision.rawValue, 6)
        XCTAssertEqual(receipt.results.map(\.actionID), request.actions.map(\.id))
        guard case .failed(let conflict) = receipt.results[1].outcome else { return XCTFail("Expected the owner's conflict receipt.") }
        XCTAssertEqual(conflict.code, .conflictingIdentity)
        let recorded = await owner.requests
        XCTAssertEqual(recorded, [request])
    }

    func testUnknownWriterReplyAndReadFailureUseRedactedTypedOutcomes() async throws {
        let f = try RenameFixture()
        let source = try f.entry("old.txt")
        let failedRead = f.workflow(occupants: { _, _, _ in throw RenameFixtureError.privateFixture })
        await expect(.unavailable) { _ = try await f.prepare(failedRead, [source], name: "new.txt") }
        let workflow = f.workflow()
        let review = try await f.prepare(workflow, [source], name: "new.txt")
        let request = try XCTUnwrap(review.request)
        let lost = RenameDiagnosticsProbe { _, _ in throw RenameFixtureError.privateFixture }
        await expect(.unknownOutcome) {
            _ = try await workflow.apply(review, authorization: f.authorization(request), using: lost)
        }
        let records = await lost.requests
        XCTAssertEqual(records, [request])
        XCTAssertFalse(String(reflecting: review).contains("new.txt"))
    }

    private func expect(_ code: FailureCode, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed failure.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if code == .unknownOutcome { XCTAssertEqual(failure.recoveryAction, .reconcileEffect, file: file, line: line) }
            XCTAssertFalse(String(reflecting: failure).contains("privateFixture"), file: file, line: line)
        } catch {
            XCTFail("Expected a typed failure.", file: file, line: line)
        }
    }
}

private struct RenameFixture: Sendable {
    let query: ExplorerQuery
    let listScope: FileScope
    let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    let context: FrozenContext
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100))
    let clock = RenameTestClock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        let scope = try Scope(installationID: InstallationID(UUID()))
        let read = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let readContext = try FrozenContext(operationID: read.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: .init(), deadline: .init(instant: wall.addingTimeInterval(30)),
            interactionPolicy: .foreground)
        query = try ExplorerQuery(operation: read, context: readContext, owner: .artifacts, rootID: UUID(),
                                  parentID: UUID(), maximumEntries: 30, deadline: deadline)
        listScope = try FileScope(rootID: query.rootID, owner: .artifacts, operation: read, scope: scope,
                                  generations: .init(), allowedActions: [.enumerate], deadline: deadline)
        context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: .init(), deadline: .init(instant: wall.addingTimeInterval(30)), interactionPolicy: .foreground)
    }

    func entry(_ name: String, kind: ExplorerEntryKind = .file, query other: ExplorerQuery? = nil) throws -> ExplorerEntry {
        let q = other ?? query
        let reference = try ProtectedFileReference(id: UUID(), rootID: q.rootID, owner: q.owner,
            operation: q.operation, scope: q.context.scope, generations: q.context.generations,
            digest: SHA256Digest(bytes: Data(repeating: 1, count: 32)), byteCount: 1, revision: 3)
        return try ExplorerEntry(reference: reference, parentID: q.parentID, name: SanitizedFileName(name), kind: kind, for: q)
    }

    func authority(revision: UInt64 = 1) -> StorageExplorerAndExport.Authority {
        .init(scope: context.scope, generations: context.generations, configurationRevision: .init(rawValue: revision))
    }

    func workflow(current: StorageExplorerAndExport.Current? = nil,
                  occupants: @escaping StorageExplorerRenaming.Occupants = { _, _, _ in [:] }) -> StorageExplorerRenaming {
        .init(current: current ?? { @Sendable _ in authority() }, occupants: occupants, clock: clock, wallClock: { wall })
    }

    func prepare(_ workflow: StorageExplorerRenaming, _ entries: [ExplorerEntry], name: String) async throws -> StorageExplorerRenaming.Review {
        try await workflow.prepare(entries, in: query, capability: listScope, name: name,
                                   operation: operation, context: context, expectedRevision: .init(rawValue: 5))
    }

    func names(_ request: MaintenanceRequest) -> [String] {
        request.actions.compactMap {
            guard case .renameFile(_, _, _, _, _, let name) = $0 else { return nil }
            return name.value
        }
    }

    func authorization(_ request: MaintenanceRequest, useWrongIDs: Bool = false) throws -> MaintenanceAuthorization {
        let decision = try DecisionRequest(id: .init(rawValue: UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: context.generations, deadline: deadline, choices: [.approve, .reject])
        let capability = try FileScope(rootID: query.rootID, owner: query.owner, operation: operation, scope: context.scope,
                                       generations: context.generations, allowedActions: [.rename], deadline: deadline)
        return try MaintenanceAuthorization(operation: operation, context: context, authority: request.authority,
            authorizedActionIDs: useWrongIDs ? [.init(rawValue: UUID())] : Set(request.actions.map(\.id)), decisionRequest: decision,
            answer: .init(requestID: decision.id, operationID: operation.operationID, attemptID: operation.attemptID,
                          generations: context.generations, choice: .approve), fileScope: capability)
    }

    func effect() -> EffectReceipt {
        .init(operationID: operation.operationID, effectID: .init(rawValue: UUID()), scope: context.scope,
              generations: context.generations, subjectIDs: [.operation(operation.operationID)], recordedAt: wall,
              certainty: .confirmed, evidence: .init(level: .independentlyObserved))
    }

    func failure(_ code: FailureCode) -> Failure {
        .init(classification: .init(domain: .persistence, code: code, phase: .committing, retry: .never,
                                    effectCertainty: .unavailable, recoveryAction: .none),
              operationID: operation.operationID, attemptID: operation.attemptID, scope: context.scope)
    }
}

private actor RenameAuthorityState {
    private(set) var current: StorageExplorerAndExport.Authority
    init(_ current: StorageExplorerAndExport.Authority) { self.current = current }
    func set(_ current: StorageExplorerAndExport.Authority) { self.current = current }
}

private actor RenameDiagnosticsProbe: DiagnosticsPort {
    private let writer: @Sendable (MaintenanceRequest, MaintenanceAuthorization) throws -> MaintenanceReceipt
    private(set) var requests: [MaintenanceRequest] = []

    init(_ writer: @escaping @Sendable (MaintenanceRequest, MaintenanceAuthorization) throws -> MaintenanceReceipt) {
        self.writer = writer
    }

    func maintain(_ request: MaintenanceRequest, authorization: MaintenanceAuthorization) async throws -> MaintenanceReceipt {
        requests.append(request)
        return try writer(request, authorization)
    }

    func record(_ event: SanitizedEvent) async throws { throw RenameFixtureError.privateFixture }
    func health(_ scope: HealthScope) async throws -> HealthReport { throw RenameFixtureError.privateFixture }
    func export(_ request: DiagnosticExport) async throws -> ExportLease { throw RenameFixtureError.privateFixture }
    func inspectFiles(_ request: ExplorerQuery, capability: FileScope) async throws -> [ExplorerEntry] {
        throw RenameFixtureError.privateFixture
    }
}

private final class RenameTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 5)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func expire() { lock.withLock { instant = MonotonicInstant(uptimeNanoseconds: 100) } }
}

private enum RenameFixtureError: Error { case privateFixture }
