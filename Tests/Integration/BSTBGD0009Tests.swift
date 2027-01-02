import ByStoreDomain
import ByStoreWidgetShared
import ByStoreWorkflows
import Foundation
@testable import ByStore
import XCTest

final class BSTBGD0009Tests: XCTestCase {
    func testAppHandoffRunsTheRealM11OwnerAtMostOnce() async throws {
        try await withManualRefresh { f in
            let fixture = try WidgetRefreshFixture(f)
            let adapter = fixture.adapter()
            let action = try await adapter.offer(deadline: fixture.deadline)
            let url = try RefreshActionIntent.destination(for: action)
            XCTAssertFalse(url.absoluteString.contains(f.before.scope.installationID.rawValue.uuidString))
            let result = try await adapter.perform(url, deadline: fixture.deadline)
            XCTAssertTrue(result.isConfirmedSuccess)
            XCTAssertEqual(result.items.map(\.operation), [f.request.plan.identity])
            let after = try await f.read()
            XCTAssertGreaterThan(try XCTUnwrap(after).revision.rawValue, f.before.revision.rawValue)
            await fails(.staleGeneration) { try await adapter.perform(url, deadline: fixture.deadline) }
            XCTAssertEqual(f.events.filter { $0 == "renewal-start" }.count, 1)
        }
    }

    func testWireAndPrivateNonceRejectUnknownOrAlteredNavigation() async throws {
        try await withManualRefresh { f in
            let fixture = try WidgetRefreshFixture(f)
            let adapter = fixture.adapter()
            let accepted = try await adapter.offer(deadline: fixture.deadline)
            let wrongNonce = try WidgetActionDTO(nonce: UUID(), kind: .openRefreshConfirmation, expiresAt: accepted.expiresAt)
            let wrongExpiry = try WidgetActionDTO(nonce: accepted.nonce, kind: .openRefreshConfirmation,
                expiresAt: accepted.expiresAt.addingTimeInterval(-1))
            for action in [wrongNonce, wrongExpiry] {
                let url = try RefreshActionIntent.destination(for: action)
                await fails(.staleGeneration) { try await adapter.perform(url, deadline: fixture.deadline) }
            }
            let other = try WidgetActionDTO(nonce: accepted.nonce, kind: .openApplication,
                selectedApplication: f.before.installedApplicationID.rawValue, expiresAt: accepted.expiresAt)
            XCTAssertThrowsError(try RefreshActionIntent.destination(for: other))
            let wrongAction = try encodedLink(other)
            await fails(.invalidInput) { try await adapter.perform(wrongAction, deadline: fixture.deadline) }
            let raw = try RefreshActionIntent.destination(for: accepted).absoluteString
            let invalid = [
                "bystore://action?widget-refresh=" + String(repeating: "A", count: 2_000),
                "bystore://action?widget-refresh=invalid!",
                raw + "&widget-refresh=second", raw + "#unexpected",
                raw.replacingOccurrences(of: "://action", with: "://private-user@action"),
                raw.replacingOccurrences(of: "://action", with: "://other")
            ]
            for candidate in invalid {
                let url = try XCTUnwrap(URL(string: candidate))
                await fails(.invalidInput) { try await adapter.perform(url, deadline: fixture.deadline) }
            }
            XCTAssertFalse(f.events.contains("renewal-start"))
            let url = try XCTUnwrap(URL(string: raw))
            let result = try await adapter.perform(url, deadline: fixture.deadline)
            XCTAssertTrue(result.isConfirmedSuccess)
        }
    }

    func testUnselectedAppCannotAcquireOrRunAnEnvelope() async throws {
        try await withManualRefresh { f in
            let fixture = try WidgetRefreshFixture(f)
            let offered = try await fixture.link()
            let adapter = RefreshWidgetAction(routing: nil, confirm: { _, _ in
                XCTFail("No app authority"); return true
            }, now: { fixture.wall })
            await fails(.unavailable) { try await adapter.offer(deadline: fixture.deadline) }
            await fails(.unavailable) { try await adapter.perform(offered, deadline: fixture.deadline) }
            XCTAssertFalse(f.events.contains("renewal-start"))
        }
    }

    func testRepeatedInvocationDuringDecisionOnlyRunsOneOwner() async throws {
        try await withManualRefresh { f in
            let fixture = try WidgetRefreshFixture(f)
            let link = try await fixture.link()
            let gate = WidgetRefreshDecision()
            let adapter = fixture.adapter(confirm: { _, _ in await gate.wait() })
            let running = Task { try await adapter.perform(link, deadline: fixture.deadline) }
            await gate.entered()
            await fails(.staleGeneration) { try await adapter.perform(link, deadline: fixture.deadline) }
            await gate.finish(true)
            let result = try await running.value
            XCTAssertTrue(result.isConfirmedSuccess)
            XCTAssertEqual(f.events.filter { $0 == "renewal-start" }.count, 1)
        }
    }

    func testRejectedAndCancelledConfirmationsCannotBeReplayed() async throws {
        for cancel in [false, true] {
            try await withManualRefresh { f in
                let fixture = try WidgetRefreshFixture(f)
                let link = try await fixture.link()
                let gate = WidgetRefreshDecision()
                let adapter = fixture.adapter(confirm: { _, _ in await gate.wait() })
                let running = Task { try await adapter.perform(link, deadline: fixture.deadline) }
                await gate.entered()
                if cancel { running.cancel() }
                await gate.finish(cancel)
                await fails(cancel ? .cancelled : .userRejected) { try await running.value }
                await fails(.staleGeneration) { try await adapter.perform(link, deadline: fixture.deadline) }
                XCTAssertFalse(f.events.contains("renewal-start"))
                let after = try await f.read()
                XCTAssertEqual(after, f.before)
            }
        }
    }

    func testBudgetExpiryBeforeAndDuringForegroundDecision() async throws {
        try await withManualRefresh { f in
            let fixture = try WidgetRefreshFixture(f)
            let link = try await fixture.link()
            let past = MonotonicDeadline(instant: f.runtime.now())
            await fails(.deadlineExceeded) { try await fixture.adapter().perform(link, deadline: past) }
            let gate = WidgetRefreshDecision()
            let adapter = fixture.adapter(confirm: { _, _ in await gate.wait() })
            let running = Task { try await adapter.perform(link, deadline: fixture.deadline) }
            await gate.entered()
            f.runtime.expire()
            await gate.finish(true)
            await fails(.deadlineExceeded) { try await running.value }
            XCTAssertFalse(f.events.contains("renewal-start"))
        }
    }

    func testStaleProjectionAndInstalledRevisionAfterApprovalFailClosed() async throws {
        for change in [WidgetRefreshObservation.Change.scope, .projection, .installed] {
            try await withManualRefresh { f in
                let fixture = try WidgetRefreshFixture(f)
                let link = try await fixture.link()
                let adapter = fixture.adapter(confirm: { _, _ in
                    await fixture.observation.change(change)
                    return true
                })
                await fails(.staleGeneration) { try await adapter.perform(link, deadline: fixture.deadline) }
                XCTAssertFalse(f.events.contains("renewal-start"))
            }
        }
    }

    func testCurrentReadFailureRemainsTypedAndConsumesTheExactRoute() async throws {
        try await withManualRefresh { f in
            let fixture = try WidgetRefreshFixture(f)
            let link = try await fixture.link()
            await fixture.observation.change(.unavailable)
            await fails(.persistenceFailure) { try await fixture.adapter().perform(link, deadline: fixture.deadline) }
            await fixture.observation.change(nil)
            await fails(.staleGeneration) { try await fixture.adapter().perform(link, deadline: fixture.deadline) }
            let after = try await f.read()
            XCTAssertEqual(after, f.before)
            XCTAssertFalse(f.events.contains("renewal-start"))
        }
    }

    func testM11UnknownResultRemainsVisibleAndReplayCannotRedispatch() async throws {
        try await withManualRefresh(.acknowledgementOnly) { f in
            let fixture = try WidgetRefreshFixture(f)
            let link = try await fixture.link()
            let result = try await fixture.adapter().perform(link, deadline: fixture.deadline)
            XCTAssertFalse(result.isConfirmedSuccess)
            guard case .completed(.recoveryRequired) = result.items.first?.outcome else {
                return XCTFail("Expected M11 recovery evidence")
            }
            let state = try await f.journal()
            XCTAssertEqual(state.state, .recoveryRequired)
            await fails(.staleGeneration) { try await fixture.adapter().perform(link, deadline: fixture.deadline) }
            XCTAssertEqual(f.events.filter { $0 == "renewal-start" }.count, 1)
        }
    }

    func testProviderReissueAndAppRestartRejectOldNonce() async throws {
        try await withManualRefresh { f in
            let original = try WidgetRefreshFixture(f)
            let link = try await original.link()
            _ = try await original.link()
            await fails(.staleGeneration) { try await original.adapter().perform(link, deadline: original.deadline) }
            let reopened = try WidgetRefreshFixture(f)
            _ = try await reopened.link()
            await fails(.staleGeneration) { try await reopened.adapter().perform(link, deadline: reopened.deadline) }
            let expired = RefreshWidgetAction(routing: original.routing, confirm: { _, _ in false },
                now: { original.wall.addingTimeInterval(601) })
            await fails(.deadlineExceeded) { try await expired.perform(link, deadline: original.deadline) }
            XCTAssertFalse(f.events.contains("renewal-start"))
        }
    }

    private func fails<T>(_ code: FailureCode, _ work: () async throws -> T,
                          file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-widget"), file: file, line: line)
        }
    }

    private func encodedLink(_ action: WidgetActionDTO) throws -> URL {
        var url = URLComponents()
        url.scheme = "bystore"
        url.host = "action"
        url.queryItems = [.init(name: "widget-refresh", value: try action.encode().base64EncodedString())]
        return try XCTUnwrap(url.url)
    }
}

private struct WidgetRefreshFixture: Sendable {
    let wall = Date(timeIntervalSince1970: 1_767_000_000)
    let deadline: MonotonicDeadline
    let observation: WidgetRefreshObservation
    let routing: WidgetRefreshRouting

    init(_ f: ManualRefreshFixture) throws {
        let selection = f.request.plan.selection
        let request = try RefreshAllAndPartialResults.Request(selection: selection,
            applications: [f.request], selfApplication: nil)
        let context = try WidgetProjectionContext(scope: selection.scope, scopeGeneration: .init(rawValue: 1),
            generations: selection.generations)
        let row = try WidgetApplicationSnapshot(installedApplicationID: f.before.installedApplicationID,
            key: f.before.key, revision: f.before.revision, displayName: .init("private-widget"),
            icon: nil, expiresAt: wall.addingTimeInterval(60), activity: .active, updateStatus: .unknown)
        let observation = WidgetRefreshObservation(context: context, row: row, wall: wall)
        self.observation = observation
        self.deadline = selection.deadline
        let wall = self.wall
        routing = WidgetRefreshRouting(observe: { _ in try await observation.read() }, prepare: { _, _ in
            let owner = RefreshAllAndPartialResults(current: { _ in selection },
                execute: { try await f.workflow().execute($0) }, clock: f.runtime)
            return (owner, request)
        }, clock: f.runtime, wallClock: { wall })
    }

    func adapter(confirm: @escaping WidgetRefreshRouting.Confirm = { _, _ in true }) -> RefreshWidgetAction {
        RefreshWidgetAction(routing: routing, confirm: confirm, now: { wall })
    }

    func link() async throws -> URL {
        let wire = try await adapter().offer(deadline: deadline)
        return try RefreshActionIntent.destination(for: wire)
    }
}

private actor WidgetRefreshObservation {
    enum Change: Sendable { case scope, projection, installed, unavailable }
    let context: WidgetProjectionContext
    let row: WidgetApplicationSnapshot
    let wall: Date
    private var changed: Change?

    init(context: WidgetProjectionContext, row: WidgetApplicationSnapshot, wall: Date) {
        self.context = context
        self.row = row
        self.wall = wall
    }

    func change(_ change: Change?) { changed = change }

    func read() throws -> WidgetRefreshRouting.Current {
        if changed == .unavailable {
            throw Failure(classification: .init(domain: .persistence, code: .persistenceFailure, phase: .observing,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        }
        let current = try WidgetProjectionContext(scope: context.scope, scopeGeneration: .init(rawValue: changed == .scope ? 2 : 1),
            generations: context.generations)
        // A projected Date may have more precision than seconds since the Unix epoch.
        let expiry = Date(timeIntervalSinceReferenceDate: wall.addingTimeInterval(600).timeIntervalSinceReferenceDate.nextUp)
        let projection = try WidgetProjection(identity: .init(revision: .init(rawValue: changed == .projection ? 2 : 1),
            schemaVersion: WidgetProjection.currentSchemaVersion), context: current, generatedAt: wall,
            expiresAt: expiry, condition: .current, applications: [row], operations: [],
            refresh: .init(schedulingState: .notScheduled), supportedActions: [.openRefreshConfirmation])
        let revision = changed == .installed ? try InstalledApplicationRevision(rawValue: row.revision.rawValue + 1) : row.revision
        return .init(context: current, projection: projection, installedRevisions: [row.installedApplicationID: revision])
    }
}

private actor WidgetRefreshDecision {
    private var decision: CheckedContinuation<Bool, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func wait() async -> Bool {
        await withCheckedContinuation {
            decision = $0
            arrival?.resume()
            arrival = nil
        }
    }

    func entered() async {
        if decision != nil { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func finish(_ value: Bool) {
        decision?.resume(returning: value)
        decision = nil
    }
}
