@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTBAK0017Tests: XCTestCase {
    private typealias Action = BackupSettingsPlaceholders.SourceAction

    func testOnlyTheInheritedEntriesArePresentedAndBothAreUnavailable() {
        XCTAssertEqual(Action.allCases, [.importSources, .exportSources])
        XCTAssertTrue(Action.allCases.allSatisfy { !$0.isAvailable })
    }

    func testBothRequestsReportUnavailableAndDispatchNoOwnerOperations() async throws {
        let f = try ArtifactRepositoryFixture(teamScoped: true)
        defer { f.cleanup() }
        let store = try await f.open()
        let before = try await f.revision(store)
        let context = try frozen(f)
        let recorder = RecordingPlaceholderOwner()

        for action in Action.allCases {
            let failure = await recorder.attempt {
                try action.request(in: context)
            }
            XCTAssertEqual(failure?.code, .unavailable)
            XCTAssertEqual(failure?.effectCertainty, .unavailable)
            XCTAssertEqual(failure?.retry, .never)
            XCTAssertEqual(failure?.scope, context.scope)
            XCTAssertEqual(failure?.operationID, context.operationID)
        }
        let downstream = await recorder.dispatched
        let after = try await f.revision(store)
        XCTAssertTrue(downstream.isEmpty)
        XCTAssertEqual(after, before)
        try await store.close()
    }

    func testCancelledTapReturnsCancelledWithoutDispatch() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let context = try frozen(f)
        let recorder = RecordingPlaceholderOwner()
        let failure = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await recorder.attempt {
                try Action.exportSources.request(in: context)
            }
        }.value
        XCTAssertEqual(failure?.code, .cancelled)
        XCTAssertEqual(failure?.effectCertainty, .cancelled)
        XCTAssertEqual(failure?.operationID, context.operationID)
        let downstream = await recorder.dispatched
        XCTAssertTrue(downstream.isEmpty)
    }

    func testHistoricalAndForeignContextsRemainUnavailableAndRedacted() throws {
        let historical = try ArtifactRepositoryFixture(teamScoped: true)
        let other = try ArtifactRepositoryFixture()
        defer {
            historical.cleanup()
            other.cleanup()
        }
        for f in [historical, other] {
            let context = try frozen(f, expires: Date(timeIntervalSince1970: 1))
            for action in Action.allCases {
                do {
                    try action.request(in: context)
                } catch let failure as Failure {
                    XCTAssertEqual(failure.code, .unavailable)
                    XCTAssertEqual(failure.scope, f.scope)
                    let privateValues = [f.installation.rawValue.uuidString, context.operationID.rawValue.uuidString,
                                         f.scope.accountID?.rawValue.uuidString, f.scope.teamID?.rawValue].compactMap { $0 }
                    for value in privateValues {
                        XCTAssertFalse(String(describing: failure).contains(value))
                        XCTAssertFalse(String(reflecting: failure).contains(value))
                    }
                }
            }
        }
    }

    private func frozen(_ fixture: ArtifactRepositoryFixture, expires: Date = Date(timeIntervalSince1970: 1_800_000_000))
        throws -> FrozenContext {
        try FrozenContext(operationID: fixture.newOperation().operationID, scope: fixture.scope,
            configurationRevision: .init(rawValue: 1), generations: fixture.generations,
            deadline: .init(instant: expires), interactionPolicy: .foreground)
    }
}

/// Records what a settings route could otherwise send to the existing owners
/// after a successful command. The unavailable entries never get past admission.
private actor RecordingPlaceholderOwner {
    enum Dispatch: Sendable { case backup, importTransfer, exportTransfer, persistence, helper }
    private(set) var dispatched: [Dispatch] = []

    func attempt(_ request: @Sendable () throws -> Void) -> Failure? {
        do {
            try request()
            dispatched.append(contentsOf: [.backup, .importTransfer, .exportTransfer, .persistence, .helper])
            return nil
        } catch { return error as? Failure }
    }
}
