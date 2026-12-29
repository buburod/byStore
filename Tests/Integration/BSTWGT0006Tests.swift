import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

#if os(iOS) && !SWIFT_PACKAGE
import ByStoreWidgetShared
import WidgetKit
#endif

@MainActor final class BSTWGT0006Tests: XCTestCase {
    func testNotBeforeDefersWithoutConsultingBudget() async throws {
        let f = try ReloadFixture()
        let budget = ReloadBudget([.requested])
        let service = f.coordinator(ReloadProjectionPort(f.snapshot), budget: budget, now: f.wall)
        let result = try await service.request(f.reload, through: f.query())
        XCTAssertEqual(result, .deferred(until: f.reload.notBefore))
        XCTAssertEqual(budget.calls, 0)
    }

    func testBudgetThrottlingPermitsLaterAdmissionAndReplayedRequestIsDeduplicated() async throws {
        let f = try ReloadFixture()
        let budget = ReloadBudget([.throttled, .requested])
        let service = f.coordinator(ReloadProjectionPort(f.snapshot), budget: budget)
        let query = try f.query()
        let throttled = try await service.request(f.reload, through: query)
        let submitted = try await service.request(f.reload, through: query)
        let repeated = try await service.request(f.reload, through: query)
        XCTAssertEqual(throttled, .throttled)
        XCTAssertEqual(submitted, .requested)
        XCTAssertEqual(repeated, .duplicate)
        XCTAssertEqual(budget.calls, 2)
    }

    func testConcurrentDuplicateRequestsHaveOnePlatformHandoff() async throws {
        let f = try ReloadFixture()
        let budget = ReloadBudget([.requested])
        let service = f.coordinator(ReloadProjectionPort(f.snapshot), budget: budget)
        let query = try f.query()
        async let first = service.request(f.reload, through: query)
        async let second = service.request(f.reload, through: query)
        let results = try await [first, second]
        XCTAssertEqual(results.filter { $0 == .requested }.count, 1)
        XCTAssertEqual(results.filter { $0 == .duplicate }.count, 1)
        XCTAssertEqual(budget.calls, 1)
    }

    func testOnlyExactOwnerRequestAndRevisionAreAdmitted() async throws {
        let f = try ReloadFixture()
        let budget = ReloadBudget([.requested])
        let port = ReloadProjectionPort(f.snapshot)
        let service = f.coordinator(port, budget: budget)
        let query = try f.query()
        let substituted = try f.intent(requestID: .init(UUID()), reason: .userRequested)
        let acknowledged = try await service.request(f.reload, through: query)
        XCTAssertEqual(acknowledged, .requested)
        await expect(.staleGeneration) { _ = try await service.request(substituted, through: query) }
        let forged = try f.intent(requestID: f.reload.requestID, reason: .userRequested)
        await expect(.integrityFailure) { _ = try await service.request(forged, through: query) }
        let newer = try ReloadFixture(context: f.context, revision: 6)
        await port.replace(newer.snapshot)
        await expect(.staleGeneration) { _ = try await service.request(f.reload, through: query) }
        XCTAssertEqual(budget.calls, 1)
    }

    func testWrongScopeOrExpiredRequestStopsBeforePlatformUse() async throws {
        let f = try ReloadFixture()
        let other = try ReloadFixture()
        let budget = ReloadBudget([.requested])
        let port = ReloadProjectionPort(f.snapshot)
        let service = f.coordinator(port, budget: budget)
        let query = try f.query()
        await expect(.staleGeneration) { _ = try await service.request(other.reload, through: query) }
        let expired = f.coordinator(port, budget: budget, now: f.reload.expiresAt)
        await expect(.deadlineExceeded) { _ = try await expired.request(f.reload, through: query) }
        let deadline = try f.query(deadline: .init(instant: f.clock.now()))
        await expect(.deadlineExceeded) { _ = try await service.request(f.reload, through: deadline) }
        let reads = await port.reads
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(budget.calls, 0)
    }

    func testLateCancellationAndStorageFailureDoNotRequestReload() async throws {
        let f = try ReloadFixture()
        let budget = ReloadBudget([.requested])
        let query = try f.query()
        let cancelled = f.coordinator(ReloadProjectionPort(f.snapshot, fault: .cancel), budget: budget)
        let result = Task { try await cancelled.request(f.reload, through: query) }
        await expect(.cancelled) { _ = try await result.value }
        let unavailable = f.coordinator(ReloadProjectionPort(f.snapshot, fault: .storage), budget: budget)
        await expect(.unavailable) { _ = try await unavailable.request(f.reload, through: query) }
        XCTAssertEqual(budget.calls, 0)
    }

    func testPlatformUnavailableDoesNotConsumeTheRequest() async throws {
        let f = try ReloadFixture()
        let budget = ReloadBudget([.unavailable, .requested])
        let service = f.coordinator(ReloadProjectionPort(f.snapshot), budget: budget)
        let query = try f.query()
        await expect(.unavailable) { _ = try await service.request(f.reload, through: query) }
        let admitted = try await service.request(f.reload, through: query)
        XCTAssertEqual(admitted, .requested)
        XCTAssertEqual(budget.calls, 2)
    }

    func testTimelinePinsExpiryAndStaleAtExactSnapshotBoundary() async throws {
        let f = try ReloadFixture()
        XCTAssertEqual(f.snapshot.freshness(at: f.snapshot.expiresAt.addingTimeInterval(-1)), .current)
        XCTAssertEqual(f.snapshot.freshness(at: f.snapshot.expiresAt), .stale)
        #if os(iOS) && !SWIFT_PACKAGE
        let wire = try f.wire()
        let provider = f.provider(.current(wire))
        let timeline = provider.timeline(at: f.wall)
        let midnight = try XCTUnwrap(f.calendar.date(byAdding: .day, value: 1, to: f.calendar.startOfDay(for: f.wall)))
        XCTAssertEqual(timeline.entries.map(\.date), [f.wall, f.wall.addingTimeInterval(3_600), midnight, f.snapshot.expiresAt])
        XCTAssertEqual(timeline.entries.first?.content, .current(wire))
        XCTAssertEqual(timeline.entries.last?.content, .stale)
        XCTAssertEqual(timeline.policy, .after(f.snapshot.expiresAt))
        let expired = f.provider(.stale(wire)).timeline(at: f.snapshot.expiresAt)
        XCTAssertEqual(expired.entries.map(\.content), [.stale])
        #endif
    }

    func testMissingIncompatibleAndFutureSnapshotsUseBoundedFallback() throws {
        let f = try ReloadFixture()
        XCTAssertEqual(f.snapshot.freshness(at: f.wall.addingTimeInterval(-1)), .futureDated)
        #if os(iOS) && !SWIFT_PACKAGE
        let warm = try f.wire()
        let providers = [ProjectionTimelineProvider(root: nil), f.provider(.unavailable(.unsupportedVersion)),
                         f.provider(.current(warm))]
        let earlier = f.wall.addingTimeInterval(-1)
        for provider in providers {
            let timeline = provider.timeline(at: earlier)
            XCTAssertEqual(timeline.entries.map(\.content), [.unavailable])
            XCTAssertEqual(timeline.entries.map(\.date), [earlier])
            XCTAssertEqual(timeline.policy, .never)
        }
        #endif
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("reload-private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("reload-private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

private struct ReloadFixture: Sendable {
    private struct Clock: MonotonicClock { func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) } }
    let clock: any MonotonicClock = Clock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let context: WidgetProjectionContext
    let snapshot: WidgetProjection
    let reload: WidgetReloadIntent

    init(context: WidgetProjectionContext? = nil, revision: UInt64 = 5) throws {
        self.context = try context ?? .init(scope: .init(installationID: .init(UUID())),
            scopeGeneration: .init(rawValue: 1), generations: .init())
        let identity = WidgetProjectionIdentity(revision: .init(rawValue: revision), schemaVersion: WidgetProjection.currentSchemaVersion)
        reload = try .init(requestID: .init(UUID()), context: self.context, projectionIdentity: identity,
            reason: .projectionChanged, notBefore: wall.addingTimeInterval(30), expiresAt: wall.addingTimeInterval(120))
        snapshot = try .init(identity: identity, context: self.context, generatedAt: wall, expiresAt: wall.addingTimeInterval(86_400),
            condition: .current, applications: [], operations: [], refresh: .init(schedulingState: .notScheduled),
            supportedActions: [], reloadIntent: reload)
    }

    func query(deadline: MonotonicDeadline = .init(instant: .init(uptimeNanoseconds: 30))) throws -> WidgetQuery {
        try .init(requestID: .init(UUID()), context: context, kind: .activeApplications, instance: .init(rawValue: UUID()),
            deadline: deadline)
    }

    func intent(requestID: RequestID, reason: WidgetReloadReason) throws -> WidgetReloadIntent {
        try .init(requestID: requestID, context: context, projectionIdentity: snapshot.identity,
            reason: reason, notBefore: reload.notBefore, expiresAt: reload.expiresAt)
    }

    func coordinator(_ port: ReloadProjectionPort, budget: ReloadBudget, now: Date? = nil) -> WidgetTimelinesAndReload {
        .init(context: context, bridge: port, clock: clock, wallClock: { now ?? reload.notBefore },
            requestIfAdmitted: { _ in budget.admit() })
    }

    #if os(iOS) && !SWIFT_PACKAGE
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    func provider(_ response: WidgetProjectionDTO.Snapshot.Read) -> ProjectionTimelineProvider {
        .init(read: { _ in response }, calendar: calendar)
    }

    func wire() throws -> WidgetProjectionDTO.Snapshot {
        let expiry = wall.addingTimeInterval(3_600)
        return try .init(revision: 5, lastUpdated: wall, expiresAt: snapshot.expiresAt, applications: [
            .init(id: UUID(), displayName: "First", activity: .active, expirationDate: expiry),
            .init(id: UUID(), displayName: "Second", activity: .active, expirationDate: expiry),
            .init(id: UUID(), displayName: "Inactive", activity: .inactive, expirationDate: wall.addingTimeInterval(90))
        ])
    }
    #endif
}

private final class ReloadBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var decisions: [WidgetTimelinesAndReload.Admission]
    private var admissions = 0

    init(_ decisions: [WidgetTimelinesAndReload.Admission]) { self.decisions = decisions }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return admissions
    }

    func admit() -> WidgetTimelinesAndReload.Admission {
        lock.lock()
        defer { lock.unlock() }
        admissions += 1
        return decisions.isEmpty ? .unavailable : decisions.removeFirst()
    }
}

private actor ReloadProjectionPort: WidgetBridgePort {
    enum Fault { case cancel, storage }
    private var snapshot: WidgetProjection
    private let fault: Fault?
    private(set) var reads = 0

    init(_ snapshot: WidgetProjection, fault: Fault? = nil) {
        self.snapshot = snapshot
        self.fault = fault
    }

    func replace(_ next: WidgetProjection) { snapshot = next }

    func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        reads += 1
        if fault == .storage { throw NSError(domain: "reload-private-sentinel", code: 4) }
        if fault == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return snapshot
    }

    func action(_ input: WidgetAction) async throws -> AppActionEnvelope { throw CancellationError() }
    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        throw CancellationError()
    }
    func invalidate(_ reason: ProjectionInvalidation) async throws { throw CancellationError() }
}
