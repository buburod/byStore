import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

#if os(iOS) && !SWIFT_PACKAGE
import AppIntents
import ByStoreWidgetShared
import SwiftUI
import WidgetKit
#endif

@MainActor final class BSTWGT0004Tests: XCTestCase {
    func testConfiguredInstancesWithSameNumberUseTheirOwnPage() async throws {
        let f = try ActivePageFixture()
        let port = ActivePagePort(f)
        let flow = f.workflow(port)
        let a = try await flow.read(f.query(instance: f.first, page: 0), configuration: f.configuration)
        let b = try await flow.read(f.query(instance: f.second, page: 1), configuration: f.configuration)
        XCTAssertEqual(a.owner.route.numericWidgetID, 1)
        XCTAssertEqual(b.owner.route.numericWidgetID, 1)
        XCTAssertEqual(a.owner.route.instance, f.first)
        XCTAssertEqual(b.owner.route.instance, f.second)
        XCTAssertEqual(a.page.index, 0)
        XCTAssertEqual(a.applications.map(\.displayName.value), ["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(b.applications.map(\.displayName.value), ["Delta"])
        XCTAssertEqual(a.pageCount, 2)
        XCTAssertEqual(b.pageCount, 2)
        #if os(iOS) && !SWIFT_PACKAGE
        let reader = f.reader(.current(try f.wire()))
        let first = reader.entry(position: f.position(f.first, 0), supportsInteraction: true, at: f.wall)
        let second = reader.entry(position: f.position(f.second, 1), supportsInteraction: true, at: f.wall)
        XCTAssertEqual(first.rows.map(\.name), ["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(second.rows.map(\.name), ["Delta"])
        XCTAssertTrue(first.hasNextPage)
        XCTAssertFalse(first.hasPreviousPage)
        XCTAssertTrue(second.hasPreviousPage)
        XCTAssertFalse(second.hasNextPage)
        XCTAssertEqual(first.position?.instance, f.first.rawValue)
        XCTAssertEqual(second.position?.instance, f.second.rawValue)
        #endif
    }

    func testEmptyPageAndAllInactiveStateDoNotSubstituteOtherApps() async throws {
        let f = try ActivePageFixture()
        let port = ActivePagePort(f)
        let flow = f.workflow(port)
        let page = try await flow.read(f.query(page: 2), configuration: f.configuration)
        XCTAssertTrue(page.applications.isEmpty)
        XCTAssertEqual(page.page.index, 2)
        let noActive = try ActivePageFixture(includeActive: false)
        let empty = try await noActive.workflow(ActivePagePort(noActive)).read(noActive.query(), configuration: f.configuration)
        XCTAssertEqual(empty.pageCount, 0)
        XCTAssertTrue(empty.applications.isEmpty)
        #if os(iOS) && !SWIFT_PACKAGE
        let reader = f.reader(.current(try f.wire()))
        XCTAssertEqual(reader.entry(position: f.position(f.first, 2), supportsInteraction: true, at: f.wall).status, .empty)
        let noActiveReader = f.reader(.current(try noActive.wire()))
        XCTAssertEqual(noActiveReader.entry(position: f.position(f.first, 0), supportsInteraction: true, at: f.wall).pageCount, 0)
        #endif
    }

    func testRepeatedPageReadDoesNotAdvanceAndUsesStableOrdering() async throws {
        let f = try ActivePageFixture()
        let reversed = try ActivePageFixture(reverse: true)
        let flow = f.workflow(ActivePagePort(f))
        let query = try f.query()
        let initial = try await flow.read(query, configuration: f.configuration)
        let repeatRead = try await flow.read(query, configuration: f.configuration)
        let reordered = try await reversed.workflow(ActivePagePort(reversed)).read(reversed.query(), configuration: f.configuration)
        XCTAssertEqual(initial.applications, repeatRead.applications)
        XCTAssertEqual(initial.applications.map(\.displayName.value), reordered.applications.map(\.displayName.value))
        #if os(iOS) && !SWIFT_PACKAGE
        let reader = f.reader(.current(try reversed.wire()))
        let position = f.position(f.first, 0)
        let a = reader.entry(position: position, supportsInteraction: true, at: f.wall)
        let b = reader.entry(position: position, supportsInteraction: true, at: f.wall)
        XCTAssertEqual(a.rows.map(\.name), b.rows.map(\.name))
        XCTAssertEqual(a.rows.map(\.name), initial.applications.map(\.displayName.value))
        #endif
    }

    func testPartialAndStaleSnapshotsNeverSupplyRefreshAuthority() async throws {
        let partial = try ActivePageFixture(condition: .partial)
        let p = try await partial.workflow(ActivePagePort(partial)).read(partial.query(), configuration: partial.configuration)
        XCTAssertFalse(p.offersRefreshConfirmation)
        XCTAssertEqual(p.applications.count, 3)
        let f = try ActivePageFixture()
        let staleAt = f.snapshot.expiresAt
        let stale = try await f.workflow(ActivePagePort(f), time: staleAt).read(f.query(), configuration: f.configuration)
        XCTAssertEqual(stale.owner.sourceFreshness, .stale)
        XCTAssertFalse(stale.offersRefreshConfirmation)
        XCTAssertTrue(stale.applications.isEmpty)
        #if os(iOS) && !SWIFT_PACKAGE
        let reader = f.reader(.stale(try f.wire()))
        let entry = reader.entry(position: f.position(f.first, 0), supportsInteraction: true, at: staleAt)
        XCTAssertEqual(entry.status, .stale)
        XCTAssertTrue(entry.rows.isEmpty)
        XCTAssertNil(try entry.refreshRequest(nonce: UUID(), at: staleAt))
        #endif
    }

    func testRefreshRequestKeepsSameNonceAndProducesOnlyNavigation() async throws {
        let f = try ActivePageFixture()
        let port = ActivePagePort(f)
        let flow = f.workflow(port)
        let query = try f.query()
        let intent = try f.intent()
        let a = try await flow.refreshConfirmation(intent, for: query, configuration: f.configuration)
        let b = try await flow.refreshConfirmation(intent, for: query, configuration: f.configuration)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.nonce, intent.nonce)
        XCTAssertEqual(a.kind, .openRefreshConfirmation)
        XCTAssertTrue(a.kind.isNavigationOnly)
        XCTAssertEqual(a.selection, .none)
        let effects = await port.effects
        XCTAssertEqual(effects, 0)
        #if os(iOS) && !SWIFT_PACKAGE
        let reader = f.reader(.current(try f.wire()))
        let entry = reader.entry(position: f.position(f.first, 0), supportsInteraction: true, at: f.wall)
        let nonce = UUID()
        let bytes = try XCTUnwrap(entry.refreshRequest(nonce: nonce, at: f.wall)).encode()
        let action = try WidgetActionDTO.decode(bytes, at: f.wall)
        XCTAssertEqual(action.nonce, nonce)
        XCTAssertEqual(action.kind, .openRefreshConfirmation)
        XCTAssertNil(action.selectedApplication)
        XCTAssertNil(try entry.refreshRequest(nonce: nonce, at: f.snapshot.expiresAt))
        #endif
    }

    func testWrongScopeMinimumRevisionAndSelectionFailClosed() async throws {
        let f = try ActivePageFixture()
        let port = ActivePagePort(f)
        let flow = f.workflow(port)
        let foreign = try WidgetProjectionContext(scope: .init(installationID: .init(UUID())),
            scopeGeneration: .init(rawValue: 1), generations: .init())
        await expect(.staleGeneration) { _ = try await flow.read(f.query(context: foreign), configuration: f.configuration) }
        await expect(.staleGeneration) { _ = try await flow.read(f.query(minimum: 6), configuration: f.configuration) }
        let query = try f.query()
        await expect(.invalidInput) {
            _ = try await flow.read(query, configuration: .init(selectedInstalledApplicationID: .init(UUID())))
        }
        let wrongKind = try f.intent(kind: .openUpdates)
        await expect(.invalidInput) { _ = try await flow.refreshConfirmation(wrongKind, for: query, configuration: f.configuration) }
        let routes = await port.routes
        XCTAssertEqual(routes, 0)
    }

    func testExpiredQueryAndLateCancellationDoNotReturnAPage() async throws {
        let f = try ActivePageFixture()
        let port = ActivePagePort(f, cancel: true)
        let flow = f.workflow(port)
        let expired = try f.query(deadline: .init(instant: f.clock.now()))
        await expect(.deadlineExceeded) { _ = try await flow.read(expired, configuration: f.configuration) }
        let query = try f.query()
        let task = Task { try await flow.read(query, configuration: f.configuration) }
        await expect(.cancelled) { _ = try await task.value }
        let reads = await port.reads
        XCTAssertEqual(reads, 1)
    }

    func testStorageFailureAndDescriptionsDoNotExposePrivateIdentifiers() async throws {
        let f = try ActivePageFixture()
        let port = ActivePagePort(f, fault: true)
        await expect(.unavailable) { _ = try await f.workflow(port).read(f.query(), configuration: f.configuration) }
        let page = try await f.workflow(ActivePagePort(f)).read(f.query(), configuration: f.configuration)
        for value in [String(describing: page), String(reflecting: page)] {
            XCTAssertFalse(value.contains("widget-private-sentinel"))
            XCTAssertFalse(value.contains(f.first.rawValue.uuidString))
        }
        #if os(iOS) && !SWIFT_PACKAGE
        let root = ActiveAppsWidgetReader(root: nil)
        XCTAssertEqual(root.entry(position: f.position(f.first, 0), supportsInteraction: true, at: f.wall).status, .unavailable)
        #endif
    }

    func testExpiryAndUnsupportedWidgetAvailability() async throws {
        let f = try ActivePageFixture()
        let page = try await f.workflow(ActivePagePort(f)).read(f.query(), configuration: f.configuration)
        XCTAssertEqual(page.applications.first?.activity, .expired)
        XCTAssertEqual(page.applications.first?.expiresAt, f.wall)
        #if os(iOS) && !SWIFT_PACKAGE
        let position = f.position(f.first, 0)
        let reader = f.reader(.current(try f.wire()))
        let current = reader.entry(position: position, supportsInteraction: true, at: f.wall)
        XCTAssertEqual(current.rows.first?.expiration, .expired)
        XCTAssertEqual(current.rows.last?.expiration, .remainingDays(0))
        XCTAssertEqual(current.refreshAfter, f.wall.addingTimeInterval(3_600))
        XCTAssertEqual(reader.entry(position: position, supportsInteraction: true, at: f.wall.addingTimeInterval(3_600))
            .rows.last?.expiration, .expired)
        let unsupported = ActiveAppsWidgetReader(load: { _ in
            XCTFail("An unsupported configuration must not access the App Group")
            return .unavailable(.missing)
        }, icon: { _ in nil }, calendar: f.calendar)
        XCTAssertEqual(unsupported.entry(position: position, supportsInteraction: false, at: f.wall).status, .unsupported)
        XCTAssertEqual(unsupported.entry(position: f.position(f.first, Int.max), supportsInteraction: true, at: f.wall).status, .unavailable)
        _ = ActiveAppsWidgetContent(entry: current) { Text("Fixture controls") }.body
        _ = activeAppsLegacyConfiguration
        #endif
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("widget-private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("widget-private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

private struct ActivePageFixture: Sendable {
    private struct Clock: MonotonicClock { func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) } }
    let clock: any MonotonicClock = Clock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 30))
    let first = WidgetInstanceIdentity(rawValue: UUID())
    let second = WidgetInstanceIdentity(rawValue: UUID())
    let configuration = M16WidgetConfiguration()
    let context: WidgetProjectionContext
    let snapshot: WidgetProjection

    init(condition: WidgetProjectionCondition = .current, includeActive: Bool = true, reverse: Bool = false) throws {
        context = try .init(scope: .init(installationID: .init(UUID())), scopeGeneration: .init(rawValue: 1), generations: .init())
        let fixtures: [(String, WidgetApplicationActivity)] = includeActive
            ? [("Delta", .active), ("Echo", .inactive), ("Charlie", .active), ("Bravo", .active), ("Alpha", .expired)]
            : [("Echo", .inactive)]
        let device = DeviceID(UUID())
        let generatedAt = wall
        let rows: [WidgetApplicationSnapshot] = try (reverse ? Array(fixtures.reversed()) : fixtures).map { title, activity in
            try .init(installedApplicationID: .init(UUID()), key: .init(deviceID: device,
                effectiveBundleID: .init("example.widget-private-sentinel.\(title.lowercased())")), revision: .init(rawValue: 1),
                displayName: .init(title), expiresAt: activity == .expired ? generatedAt : generatedAt.addingTimeInterval(3_600),
                activity: activity, updateStatus: .unknown)
        }
        snapshot = try .init(identity: .init(revision: .init(rawValue: 5), schemaVersion: WidgetProjection.currentSchemaVersion),
            context: context, generatedAt: wall, expiresAt: wall.addingTimeInterval(7_200), condition: condition,
            applications: rows, operations: [], refresh: .init(schedulingState: .notScheduled),
            supportedActions: condition == .current ? [.openRefreshConfirmation] : [])
    }

    func query(instance: WidgetInstanceIdentity? = nil, page: Int = 0, context: WidgetProjectionContext? = nil,
               minimum: UInt64? = nil, deadline: MonotonicDeadline? = nil) throws -> WidgetQuery {
        try .init(requestID: .init(UUID()), context: context ?? self.context, kind: .activeApplications,
            instance: instance ?? first, page: .init(index: page, size: 3),
            minimumRevision: minimum.map(ProjectionRevision.init(rawValue:)), deadline: deadline ?? self.deadline)
    }

    func intent(kind: WidgetActionKind = .openRefreshConfirmation) throws -> WidgetAction {
        try .init(nonce: .init(id: UUID()), kind: kind, selection: .none, context: context,
            projectionIdentity: snapshot.identity, expiresAt: wall.addingTimeInterval(30), deadline: deadline)
    }

    func workflow(_ port: ActivePagePort, time: Date? = nil) -> ActiveAppsWidgetProjection {
        .init(bridge: port, clock: clock, wallClock: { time ?? wall })
    }

    #if os(iOS) && !SWIFT_PACKAGE
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    func wire() throws -> WidgetProjectionDTO.Snapshot {
        let row: [WidgetProjectionDTO.Snapshot.Application] = try snapshot.applications.map {
            try .init(id: $0.installedApplicationID.rawValue, displayName: $0.displayName.value,
                activity: XCTUnwrap(WidgetProjectionDTO.Snapshot.Activity(rawValue: $0.activity.rawValue)),
                expirationDate: $0.expiresAt)
        }
        return try .init(revision: 5, lastUpdated: wall, expiresAt: snapshot.expiresAt, applications: row,
            supportedActions: [.openRefreshConfirmation])
    }

    func reader(_ response: WidgetProjectionDTO.Snapshot.Read) -> ActiveAppsWidgetReader {
        .init(load: { _ in response }, icon: { _ in nil }, calendar: calendar)
    }

    func position(_ instance: WidgetInstanceIdentity, _ page: Int) -> ActiveAppsWidgetPosition {
        .init(instance: instance.rawValue, numericID: 1, page: page)
    }
    #endif
}

private actor ActivePagePort: WidgetBridgePort {
    private let fixture: ActivePageFixture
    private let fault: Bool
    private let cancel: Bool
    private(set) var reads = 0
    private(set) var routes = 0
    private(set) var effects = 0

    init(_ fixture: ActivePageFixture, fault: Bool = false, cancel: Bool = false) {
        self.fixture = fixture
        self.fault = fault
        self.cancel = cancel
    }

    func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        reads += 1
        if fault { throw NSError(domain: "widget-private-sentinel", code: 7) }
        if cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return fixture.snapshot
    }

    func action(_ input: WidgetAction) async throws -> AppActionEnvelope {
        routes += 1
        return try .init(validating: input, against: fixture.snapshot, currentContext: fixture.context,
            currentInstalledRevisions: Dictionary(uniqueKeysWithValues:
                fixture.snapshot.applications.map { ($0.installedApplicationID, $0.revision) }),
            at: fixture.wall, monotonicNow: fixture.clock.now())
    }

    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        effects += 1
        throw CancellationError()
    }

    func invalidate(_ reason: ProjectionInvalidation) async throws { effects += 1 }
}
