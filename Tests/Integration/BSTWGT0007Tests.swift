import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

#if os(iOS) && !SWIFT_PACKAGE
import AppIntents
import ByStoreWidgetShared
#endif

@MainActor final class BSTWGT0007Tests: XCTestCase {
    func testUnknownAndAbsentSelectionResolveToFallbackWithoutSubstitution() async throws {
        let f = try SelectionIntentFixture()
        let flow = f.workflow(SelectionIntentPort(f.snapshot))
        let query = try f.query()
        let unknown = try await flow.resolve(.init(selectedInstalledApplicationID: .init(UUID())), kind: .appDetail, through: query)
        let absent = try await flow.resolve(.init(), kind: .appDetail, through: query)
        XCTAssertEqual(unknown.applicationSelection, .fallback)
        XCTAssertEqual(absent.applicationSelection, .fallback)
        XCTAssertEqual(absent.route.numericWidgetID, 1)
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            XCTAssertNil(SelectAppIntent().app)
            let native = WidgetInstalledAppQuery(session: try f.session(), now: { f.wall })
            let missing = try await native.entities(for: [UUID()])
            XCTAssertTrue(missing.isEmpty)
        }
        #endif
    }

    func testKnownSelectionUsesExactOpaqueIDAndCurrentOwnerRevision() async throws {
        let f = try SelectionIntentFixture()
        let row = try XCTUnwrap(f.snapshot.applications.first)
        let query = try f.query()
        let projected = try await f.workflow(SelectionIntentPort(f.snapshot)).resolve(
            .init(selectedInstalledApplicationID: row.installedApplicationID, numericWidgetID: -34),
            kind: .lockScreenIcon, through: query)
        XCTAssertEqual(projected.applicationSelection, .resolved(row))
        XCTAssertEqual(projected.context, query.context)
        XCTAssertEqual(projected.sourceProjectionIdentity, f.snapshot.identity)
        XCTAssertEqual(projected.route.numericWidgetID, -34)
        XCTAssertEqual(projected.route.instance, query.instance)
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            let native = WidgetInstalledAppQuery(session: try f.session(), now: { f.wall })
            let exact = try await native.entities(for: [row.installedApplicationID.rawValue, UUID()])
            XCTAssertEqual(exact.map(\.id), [row.installedApplicationID.rawValue])
            XCTAssertEqual(exact.map(\.name), [row.displayName.value])
        }
        #endif
    }

    func testUnknownWidgetInstanceAndMismatchedRouteRejectPageTurns() async throws {
        let f = try SelectionIntentFixture()
        let owner = try await f.owner()
        let state = M16WidgetPaginationState(route: owner.route, page: try .init(index: 0, size: 3))
        let other = try await f.owner(instance: .init(rawValue: UUID()))
        XCTAssertThrowsError(try f.move("down", of: state, route: other.route)) { error in
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
        }
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            let session = try f.session()
            let binding = try XCTUnwrap(WidgetUpdateIntent().page(instance: f.instance.rawValue, at: f.wall, session: session))
            var intent = PaginationIntent(binding: binding, direction: "down")
            intent.instanceID = UUID().uuidString
            XCTAssertFalse(intent.consume(in: session, at: f.wall))
            intent.instanceID = binding.instance.uuidString
            intent.widgetKind = "other.widget"
            XCTAssertFalse(intent.consume(in: session, at: f.wall))
            intent.widgetKind = WidgetIntentSession.activeAppsKind
            intent.numericID = 33
            XCTAssertFalse(intent.consume(in: session, at: f.wall))
            XCTAssertEqual(session.page(instance: binding.instance, numericID: binding.numericID, at: f.wall)?.page, 0)
        }
        #endif
    }

    func testInvalidDirectionsPreservePageAndExactValidDirectionWorks() async throws {
        let f = try SelectionIntentFixture()
        let owner = try await f.owner()
        let initial = M16WidgetPaginationState(route: owner.route, page: try .init(index: 0, size: 3))
        let wrong = ["", "UP", "down ", "sideways", "up\u{200B}", String(repeating: "x", count: 4_096)]
        for direction in wrong { XCTAssertEqual(try f.move(direction, of: initial), initial) }
        XCTAssertEqual(try f.move("down", of: initial).page.index, 1)
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            let session = try f.session()
            let initial = try XCTUnwrap(WidgetUpdateIntent().page(instance: f.instance.rawValue, at: f.wall, session: session))
            for direction in wrong {
                XCTAssertFalse(PaginationIntent(binding: initial, direction: direction).consume(in: session, at: f.wall))
            }
            XCTAssertTrue(PaginationIntent(binding: initial, direction: "down").consume(in: session, at: f.wall))
        }
        #endif
    }

    func testPageMemoryLossStartsAtPageZeroAndOldTokenCannotReplay() async throws {
        let f = try SelectionIntentFixture()
        let owner = try await f.owner()
        let initial = M16WidgetPaginationState(route: owner.route, page: try .init(index: 0, size: 3))
        let previous = try f.move("down", of: initial)
        XCTAssertEqual(previous.page.index, 1)
        XCTAssertEqual(try f.move("up", of: previous), initial)
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            let session = try f.session()
            let configure = WidgetUpdateIntent()
            let first = try XCTUnwrap(configure.page(instance: f.instance.rawValue, at: f.wall, session: session))
            let intent = PaginationIntent(binding: first, direction: "down")
            XCTAssertTrue(intent.consume(in: session, at: f.wall))
            XCTAssertFalse(intent.consume(in: session, at: f.wall))
            XCTAssertEqual(configure.page(instance: first.instance, at: f.wall, session: session)?.page, 1)
            let reconstructed = try f.session()
            XCTAssertFalse(intent.consume(in: reconstructed, at: f.wall))
            let reset = try XCTUnwrap(configure.page(instance: first.instance, at: f.wall, session: reconstructed))
            XCTAssertEqual(reset.page, 0)
            XCTAssertNotEqual(reset.turnToken, first.turnToken)
            XCTAssertFalse(intent.consume(in: reconstructed, at: f.wall))
        }
        #endif
    }

    func testSharedNumericDefaultNeverAliasesTwoStableInstances() async throws {
        let f = try SelectionIntentFixture()
        let a = try await f.owner()
        let other = WidgetInstanceIdentity(rawValue: UUID())
        let b = try await f.owner(instance: other)
        XCTAssertEqual(a.route.numericWidgetID, b.route.numericWidgetID)
        XCTAssertNotEqual(a.route.instance, b.route.instance)
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            let session = try f.session()
            let configuration = WidgetUpdateIntent()
            let a = try XCTUnwrap(configuration.page(instance: f.instance.rawValue, at: f.wall, session: session))
            let b = try XCTUnwrap(configuration.page(instance: other.rawValue, at: f.wall, session: session))
            XCTAssertEqual(configuration.effectiveNumericID, 1)
            XCTAssertEqual(a.numericID, b.numericID)
            XCTAssertTrue(PaginationIntent(binding: a, direction: "down").consume(in: session, at: f.wall))
            XCTAssertEqual(configuration.page(instance: b.instance, at: f.wall, session: session)?.page, 0)
        }
        #endif
    }

    func testStaleProjectionCannotResolveCurrentSelectionOrConsumeNativeTurn() async throws {
        let f = try SelectionIntentFixture()
        let row = try XCTUnwrap(f.snapshot.applications.first)
        let expires = f.snapshot.expiresAt
        let projected = try await f.workflow(SelectionIntentPort(f.snapshot), time: expires).resolve(
            .init(selectedInstalledApplicationID: row.installedApplicationID), kind: .appDetail, through: f.query())
        XCTAssertEqual(projected.sourceFreshness, .stale)
        XCTAssertEqual(projected.applicationSelection, .fallback)
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            let session = try f.session()
            let page = try XCTUnwrap(WidgetUpdateIntent().page(instance: f.instance.rawValue, at: f.wall, session: session))
            XCTAssertFalse(PaginationIntent(binding: page, direction: "down").consume(in: session, at: expires))
            let query = WidgetInstalledAppQuery(session: session, now: { expires })
            let entities = try await query.suggestedEntities()
            XCTAssertTrue(entities.isEmpty)
        }
        #endif
    }

    func testOwnerReadRevalidatesScopeAfterAwaitAndPropagatesCancellation() async throws {
        let f = try SelectionIntentFixture()
        let foreign = try SelectionIntentFixture()
        let query = try f.query()
        let wrongPort = SelectionIntentPort(foreign.snapshot)
        await expect(.staleGeneration) {
            _ = try await f.workflow(wrongPort).resolve(.init(), kind: .appDetail, through: query)
        }
        let cancel = SelectionIntentPort(f.snapshot, fault: .cancel)
        let task = Task { try await f.workflow(cancel).resolve(.init(), kind: .appDetail, through: query) }
        await expect(.cancelled) { _ = try await task.value }
    }

    func testRedactedStorageFaultAndBoundedPickerRequests() async throws {
        let f = try SelectionIntentFixture()
        let port = SelectionIntentPort(f.snapshot, fault: .storage)
        await expect(.unavailable) {
            _ = try await f.workflow(port).resolve(.init(), kind: .appDetail, through: f.query())
        }
        let owner = try await f.owner()
        XCTAssertFalse(String(describing: owner).contains(f.instance.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: owner).contains(f.instance.rawValue.uuidString))
        #if os(iOS) && !SWIFT_PACKAGE
        if #available(iOS 17.0, *) {
            let query = WidgetInstalledAppQuery(session: try f.session(), now: { f.wall })
            let suggestions = try await query.suggestedEntities()
            XCTAssertEqual(suggestions.map(\.name), ["App 0", "App 1", "App 2", "App 3"])
            let oversized = try await query.entities(for: (0...256).map { _ in UUID() })
            XCTAssertTrue(oversized.isEmpty)
        }
        #endif
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("intent-private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("intent-private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

private struct SelectionIntentFixture: Sendable {
    private struct Clock: MonotonicClock { func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) } }
    let clock: any MonotonicClock = Clock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let instance = WidgetInstanceIdentity(rawValue: UUID())
    let snapshot: WidgetProjection

    init() throws {
        let context = try WidgetProjectionContext(scope: .init(installationID: .init(UUID())),
            scopeGeneration: .init(rawValue: 1), generations: .init())
        let device = DeviceID(UUID())
        let expiration = wall.addingTimeInterval(3600)
        let rows: [WidgetApplicationSnapshot] = try (0..<5).map { index in
            try .init(installedApplicationID: .init(UUID()), key: .init(deviceID: device,
                effectiveBundleID: .init("example.intent-private-sentinel.\(index)")), revision: .init(rawValue: 1),
                displayName: .init("App \(index)"), expiresAt: expiration, activity: index == 4 ? .inactive : .active,
                updateStatus: .unknown)
        }
        snapshot = try .init(identity: .init(revision: .init(rawValue: 4), schemaVersion: WidgetProjection.currentSchemaVersion),
            context: context, generatedAt: wall, expiresAt: wall.addingTimeInterval(7200), condition: .current,
            applications: rows, operations: [], refresh: .init(schedulingState: .notScheduled), supportedActions: [])
    }

    func query(instance: WidgetInstanceIdentity? = nil) throws -> WidgetQuery {
        try .init(requestID: .init(UUID()), context: snapshot.context, kind: .activeApplications,
            instance: instance ?? self.instance, deadline: .init(instant: .init(uptimeNanoseconds: 30)))
    }

    func workflow(_ port: SelectionIntentPort, time: Date? = nil) -> WidgetSelectionAndPagination {
        .init(bridge: port, clock: clock, wallClock: { time ?? wall })
    }

    func owner(instance: WidgetInstanceIdentity? = nil) async throws -> M16WidgetOwnerProjection {
        try await workflow(SelectionIntentPort(snapshot)).resolve(.init(), kind: .activeApplications, through: query(instance: instance))
    }

    func move(_ direction: String, of state: M16WidgetPaginationState, route: M16WidgetInstanceRoute? = nil) throws
        -> M16WidgetPaginationState {
        try M16Settings.applyingPagination(direction: direction, route: route ?? state.route,
            currentContext: snapshot.context, projection: snapshot, currentProjectionIdentity: snapshot.identity,
            at: wall, to: state)
    }

    #if os(iOS) && !SWIFT_PACKAGE
    func session() throws -> WidgetIntentSession {
        let applications: [WidgetProjectionDTO.Snapshot.Application] = try snapshot.applications.map { row in
            try .init(id: row.installedApplicationID.rawValue, displayName: row.displayName.value,
                activity: row.activity == .active ? .active : .inactive, expirationDate: row.expiresAt)
        }
        let wire = try WidgetProjectionDTO.Snapshot(revision: 4, lastUpdated: wall, expiresAt: snapshot.expiresAt,
            applications: applications)
        return WidgetIntentSession(read: { $0 < wire.expiresAt ? .current(wire) : .stale(wire) })
    }
    #endif
}

private actor SelectionIntentPort: WidgetBridgePort {
    enum Fault { case cancel, storage }
    let snapshot: WidgetProjection
    let fault: Fault?

    init(_ snapshot: WidgetProjection, fault: Fault? = nil) {
        self.snapshot = snapshot
        self.fault = fault
    }

    func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        if fault == .storage { throw NSError(domain: "intent-private-sentinel", code: 4) }
        if fault == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return snapshot
    }

    func action(_ input: WidgetAction) async throws -> AppActionEnvelope { throw CancellationError() }
    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        throw CancellationError()
    }
    func invalidate(_ reason: ProjectionInvalidation) async throws { throw CancellationError() }
}
