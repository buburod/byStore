import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

#if os(iOS) && !SWIFT_PACKAGE
import ByStoreWidgetShared
import Intents
import SwiftUI
import WidgetKit
#endif

@MainActor final class BSTWGT0003Tests: XCTestCase {
    func testReadsBothLockScreenVariantsForTheExactSelection() async throws {
        let f = try LockScreenFixture()
        let port = LockScreenPort(f)
        for kind in [WidgetKind.lockScreenIcon, .lockScreenText] {
            let query = try f.query(kind)
            let value = try await f.workflow(port).read(query)
            XCTAssertEqual(value.identity, f.snapshot.identity)
            XCTAssertEqual(value.applications.first?.installedApplicationID, f.selected)
        }
        let stats = await port.calls
        XCTAssertEqual(stats, [2, 0, 0])
    }

    func testUnknownSelectionCannotDisplayAnotherApp() async throws {
        let f = try LockScreenFixture()
        let port = LockScreenPort(f)
        await expect(.staleGeneration) {
            _ = try await f.workflow(port).read(f.query(.lockScreenIcon, selected: .init(UUID())))
        }

        #if os(iOS) && !SWIFT_PACKAGE
        let wire = try f.wire()
        let reader = f.reader(.current(wire))
        XCTAssertEqual(reader.entry(selection: UUID(), supportsFamily: true, at: f.wall).status, .unavailable)
        XCTAssertEqual(reader.entry(selection: nil, supportsFamily: true, at: f.wall).status, .unavailable)
        #endif
    }

    func testExpiredApplicationUsesTheExpiredStateOnBothCompactLayouts() async throws {
        let f = try LockScreenFixture(activity: .expired)
        let port = LockScreenPort(f)
        let projection = try await f.workflow(port).read(f.query(.lockScreenText))
        XCTAssertEqual(projection.applications.first?.activity, .expired)

        #if os(iOS) && !SWIFT_PACKAGE
        let reader = f.reader(.current(try f.wire(activity: .expired)))
        let entry = reader.entry(selection: f.opaqueID, supportsFamily: true, at: f.wall)
        XCTAssertEqual(entry.status, .expired)
        for style in [LockScreenWidgetStyle.icon, .text] {
            _ = LockScreenWidgetContent(entry: entry, style: style).body
        }
        #endif
    }

    func testUnsupportedFamilyDoesNotOpenTheProjectionAndHasLegacyFallback() async throws {
        let f = try LockScreenFixture()
        let port = LockScreenPort(f)
        await expect(.invalidInput) { _ = try await f.workflow(port).read(f.query(.appDetail)) }
        let stats = await port.calls
        XCTAssertEqual(stats, [0, 0, 0])

        #if os(iOS) && !SWIFT_PACKAGE
        let reader = LockScreenWidgetReader(load: { _ in
            XCTFail("An unsupported family must not read any projection")
            return .unavailable(.missing)
        }, icon: { _ in nil }, calendar: f.calendar)
        XCTAssertEqual(reader.entry(selection: f.opaqueID, supportsFamily: false, at: f.wall).status, .unsupported)
        for style in [LockScreenWidgetStyle.icon, .text] {
            _ = LockScreenWidgetConfiguration<INIntent>(style: style, reader: reader, selection: { _ in nil }).body
        }
        #endif
    }

    func testCountdownUsesCalendarDaysAndExpiresAtTheExactInstant() async throws {
        let f = try LockScreenFixture()
        let port = LockScreenPort(f)
        let observed = try await f.workflow(port).read(f.query(.lockScreenIcon))
        XCTAssertEqual(observed.applications.first?.expiresAt, f.wall.addingTimeInterval(3600))

        #if os(iOS) && !SWIFT_PACKAGE
        let reader = f.reader(.current(try f.wire()))
        let active = reader.entry(selection: f.opaqueID, supportsFamily: true, at: f.wall)
        XCTAssertEqual(active.status, .remainingDays(0))
        XCTAssertEqual(active.refreshAfter, f.wall.addingTimeInterval(3600))
        XCTAssertEqual(reader.entry(selection: f.opaqueID, supportsFamily: true, at: f.wall.addingTimeInterval(3600)).status, .expired)
        #endif
    }

    func testStaleAndMissingSnapshotsDoNotDisplayCurrentPrivateState() async throws {
        let f = try LockScreenFixture()
        let port = LockScreenPort(f)
        let staleAt = f.snapshot.expiresAt
        let workflow = LockScreenWidgetProjection(bridge: port, clock: f.clock, wallClock: { staleAt })
        let value = try await workflow.read(f.query(.lockScreenIcon))
        XCTAssertEqual(value.freshness(at: staleAt), .stale)

        #if os(iOS) && !SWIFT_PACKAGE
        let stale = f.reader(.stale(try f.wire())).entry(selection: f.opaqueID, supportsFamily: true, at: staleAt)
        XCTAssertEqual(stale.status, .stale)
        XCTAssertNil(stale.icon)
        XCTAssertNil(stale.name)
        XCTAssertEqual(LockScreenWidgetReader(root: nil).entry(selection: f.opaqueID, supportsFamily: true, at: f.wall).status, .unavailable)
        #endif
    }

    func testNavigationPreservesOnlyTheExactOwnerEnvelope() async throws {
        let f = try LockScreenFixture()
        let port = LockScreenPort(f)
        let action = try f.action()
        let envelope = try await f.workflow(port).navigation(action, for: f.query(.lockScreenIcon))
        XCTAssertEqual(envelope.selection, action.selection)
        XCTAssertEqual(envelope.nonce, action.nonce)
        XCTAssertEqual(envelope.projectionIdentity, action.projectionIdentity)
        XCTAssertTrue(envelope.kind.isNavigationOnly)
        XCTAssertFalse(String(reflecting: envelope).contains("fixture-private-value"))
        let stats = await port.calls
        XCTAssertEqual(stats, [0, 1, 0])
    }

    func testNavigationRejectsWrongSelectionScopeAndMinimumRevisionBeforeOwnerUse() async throws {
        let f = try LockScreenFixture()
        let port = LockScreenPort(f)
        let flow = f.workflow(port)
        let query = try f.query(.lockScreenText)
        let mismatched = try f.action(selected: .init(UUID()))
        await expect(.invalidInput) { _ = try await flow.navigation(mismatched, for: query) }
        let foreign = try WidgetProjectionContext(scope: .init(installationID: .init(UUID())),
            scopeGeneration: .init(rawValue: 1), generations: .init())
        await expect(.staleGeneration) { _ = try await flow.navigation(f.action(context: foreign), for: query) }
        await expect(.staleGeneration) {
            _ = try await flow.navigation(f.action(), for: f.query(.lockScreenIcon, minimum: .init(rawValue: 6)))
        }
        let stats = await port.calls
        XCTAssertEqual(stats, [0, 0, 0])
    }

    func testLateCancellationAndStorageFailureDoNotPublishOrRoute() async throws {
        let f = try LockScreenFixture()
        let fault = LockScreenPort(f, fault: true)
        await expect(.unavailable) { _ = try await f.workflow(fault).read(f.query(.lockScreenText)) }
        let cancel = LockScreenPort(f, cancel: true)
        let task = Task { try await f.workflow(cancel).navigation(f.action(), for: f.query(.lockScreenIcon)) }
        await expect(.cancelled) { _ = try await task.value }
        let stats = await cancel.calls
        XCTAssertEqual(stats, [0, 1, 0])
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("fixture-private-value"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

private struct LockScreenFixture: Sendable {
    private struct Clock: MonotonicClock { func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) } }
    let clock: any MonotonicClock = Clock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 30))
    let selected = InstalledAppID(UUID())
    let opaqueID = UUID()
    let context: WidgetProjectionContext
    let snapshot: WidgetProjection

    init(activity: WidgetApplicationActivity = .active) throws {
        context = try .init(scope: .init(installationID: .init(UUID())), scopeGeneration: .init(rawValue: 1), generations: .init())
        snapshot = try .init(identity: .init(revision: .init(rawValue: 5), schemaVersion: WidgetProjection.currentSchemaVersion),
            context: context, generatedAt: wall, expiresAt: wall.addingTimeInterval(7200), condition: .current,
            applications: [.init(installedApplicationID: selected, key: .init(deviceID: .init(UUID()),
                effectiveBundleID: .init("example.fixture-private-value")), revision: .init(rawValue: 1),
                displayName: .init("Example"), expiresAt: activity == .expired ? wall : wall.addingTimeInterval(3600),
                activity: activity, updateStatus: .unknown)], operations: [], refresh: .init(schedulingState: .notScheduled),
            supportedActions: [.openApplication])
    }

    func query(_ kind: WidgetKind, selected: InstalledAppID? = nil, minimum: ProjectionRevision? = nil) throws -> WidgetQuery {
        try .init(requestID: .init(UUID()), context: context, kind: kind, instance: .init(rawValue: UUID()),
            selectedInstalledApplicationID: selected ?? self.selected, minimumRevision: minimum, deadline: deadline)
    }

    func action(selected: InstalledAppID? = nil, context: WidgetProjectionContext? = nil) throws -> WidgetAction {
        try .init(nonce: .init(id: UUID()), kind: .openApplication, selection: .installedApplication(selected ?? self.selected),
            context: context ?? self.context, projectionIdentity: snapshot.identity, expiresAt: wall.addingTimeInterval(30), deadline: deadline)
    }

    func workflow(_ port: LockScreenPort) -> LockScreenWidgetProjection { .init(bridge: port, clock: clock, wallClock: { wall }) }

    #if os(iOS) && !SWIFT_PACKAGE
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    func wire(activity: WidgetProjectionDTO.Snapshot.Activity = .active) throws -> WidgetProjectionDTO.Snapshot {
        try .init(revision: 5, lastUpdated: wall, expiresAt: snapshot.expiresAt,
            applications: [.init(id: opaqueID, displayName: "Example", activity: activity,
                expirationDate: activity == .expired ? wall : wall.addingTimeInterval(3600))])
    }

    func reader(_ response: WidgetProjectionDTO.Snapshot.Read) -> LockScreenWidgetReader {
        .init(load: { _ in response }, icon: { _ in nil }, calendar: calendar)
    }
    #endif
}

private actor LockScreenPort: WidgetBridgePort {
    private let fixture: LockScreenFixture
    private let fault: Bool
    private let cancel: Bool
    private var reads = 0
    private var routes = 0
    private var effects = 0

    init(_ fixture: LockScreenFixture, fault: Bool = false, cancel: Bool = false) {
        self.fixture = fixture
        self.fault = fault
        self.cancel = cancel
    }

    var calls: [Int] { [reads, routes, effects] }

    func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        reads += 1
        if fault { throw NSError(domain: "fixture-private-value", code: 11) }
        return fixture.snapshot
    }

    func action(_ input: WidgetAction) async throws -> AppActionEnvelope {
        routes += 1
        let result = try AppActionEnvelope(validating: input, against: fixture.snapshot, currentContext: fixture.context,
            currentInstalledRevisions: Dictionary(uniqueKeysWithValues:
                fixture.snapshot.applications.map { ($0.installedApplicationID, $0.revision) }),
            at: fixture.wall, monotonicNow: fixture.clock.now())
        if cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return result
    }

    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        effects += 1
        throw CancellationError()
    }

    func invalidate(_ reason: ProjectionInvalidation) async throws { effects += 1 }
}
