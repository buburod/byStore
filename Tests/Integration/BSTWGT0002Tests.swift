import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

#if os(iOS) && !SWIFT_PACKAGE
import AppIntents
import ByStoreWidgetShared
import Intents
import SwiftUI
import WidgetKit
#endif

@MainActor final class BSTWGT0002Tests: XCTestCase {
    func testReadsTheExactSelectedApplicationWithoutDispatch() async throws {
        let f = try AppDetailFixture()
        let port = DetailReadPort(try f.projection())
        let query = try f.query()
        let display = try await f.workflow(port).read(query)
        XCTAssertEqual(display.application.installedApplicationID, f.first)
        XCTAssertEqual(display.application.expiresAt, f.wall.addingTimeInterval(30))
        XCTAssertEqual(display.freshness, .current)
        XCTAssertEqual(display.revision.rawValue, 4)
        let reads = await port.reads
        XCTAssertEqual(reads, [query])
        let effects = await port.effects
        XCTAssertEqual(effects, 0)
        XCTAssertFalse(String(reflecting: display).contains("fixture-private-value"))

        #if os(iOS) && !SWIFT_PACKAGE
        let wire = try f.wire()
        let reader = AppDetailEntryReader(load: { _ in .current(wire) }, icon: { _ in nil })
        let entry = reader.entry(selection: f.opaqueFirst, at: f.wall)
        XCTAssertEqual(entry.content, .selected(name: "First", status: .active(f.wall.addingTimeInterval(30)), icon: nil))
        XCTAssertEqual(entry.refreshAfter, f.wall.addingTimeInterval(30))
        _ = AppDetailWidgetContent(entry: entry).body
        #endif
    }

    func testUnknownSelectionCannotSubstituteAnotherApplication() async throws {
        let f = try AppDetailFixture()
        let port = DetailReadPort(try f.projection())
        await expect(.staleGeneration) { _ = try await f.workflow(port).read(f.query(app: .init(UUID()))) }
        let effects = await port.effects
        XCTAssertEqual(effects, 0)

        #if os(iOS) && !SWIFT_PACKAGE
        let wire = try f.wire()
        let reader = AppDetailEntryReader(load: { _ in .current(wire) }, icon: { _ in nil })
        XCTAssertEqual(reader.entry(selection: UUID(), at: f.wall).content, .unavailable)
        XCTAssertEqual(reader.entry(selection: nil, at: f.wall).content, .chooseApplication)
        #endif
    }

    func testOnlyDetailQueriesMayEnterThisReadPath() async throws {
        let f = try AppDetailFixture()
        let port = DetailReadPort(try f.projection())
        let wrong = try WidgetQuery(requestID: .init(UUID()), context: f.context, kind: .lockScreenIcon,
            instance: .init(rawValue: UUID()), selectedInstalledApplicationID: f.first, deadline: f.deadline)
        await expect(.invalidInput) { _ = try await f.workflow(port).read(wrong) }
        let reads = await port.reads
        XCTAssertTrue(reads.isEmpty)

        #if os(iOS) && !SWIFT_PACKAGE
        let reader = AppDetailEntryReader(load: { _ in XCTFail("Unavailable APIs must not read"); return .unavailable(.missing) },
            icon: { _ in nil })
        XCTAssertEqual(reader.entry(selection: f.opaqueFirst, configurationAvailable: false, at: f.wall).content, .unsupported)
        _ = AppDetailLegacyWidget<INIntent>(reader: reader, selection: { _ in nil }).body
        if #available(iOS 17, *) {
            _ = AppDetailModernWidget<DetailConfigurationFixture>(reader: reader, selection: { _ in nil }).body
        }
        #endif
    }

    func testRejectsForeignScopeAndChangedGenerationsAfterRead() async throws {
        let f = try AppDetailFixture()
        let other = try WidgetProjectionContext(scope: .init(installationID: .init(UUID())),
            scopeGeneration: .init(rawValue: 1), generations: .init())
        let newer = try WidgetProjectionContext(scope: f.context.scope, scopeGeneration: .init(rawValue: 2), generations: .init())
        for wrong in [other, newer] {
            let port = DetailReadPort(try f.projection(context: wrong))
            await expect(.staleGeneration) { _ = try await f.workflow(port).read(f.query()) }
            let effects = await port.effects
            XCTAssertEqual(effects, 0)
        }
    }

    func testStaleProjectionIsDisplayOnlyAndCurrentRequirementRejectsIt() async throws {
        let f = try AppDetailFixture()
        let port = DetailReadPort(try f.projection())
        let instant = f.wall.addingTimeInterval(60)
        let result = try await f.workflow(port, now: instant).read(f.query())
        XCTAssertEqual(result.freshness, .stale)
        await expect(.deadlineExceeded) { _ = try await f.workflow(port, now: instant).read(f.query(freshness: .currentOnly)) }

        #if os(iOS) && !SWIFT_PACKAGE
        let wire = try f.wire()
        let reader = AppDetailEntryReader(load: { _ in .stale(wire) }, icon: { _ in nil })
        let entry = reader.entry(selection: f.opaqueFirst, at: instant)
        XCTAssertEqual(entry.content, .selected(name: "First", status: .stale, icon: nil))
        XCTAssertNil(entry.refreshAfter)
        #endif
    }

    func testUnavailableAndPartialOwnerStateRemainDistinct() async throws {
        let f = try AppDetailFixture()
        let unavailable = DetailReadPort(try f.projection(condition: .unknown))
        await expect(.unavailable) { _ = try await f.workflow(unavailable).read(f.query()) }
        let partial = DetailReadPort(try f.projection(condition: .partial))
        let observed = try await f.workflow(partial).read(f.query())
        XCTAssertEqual(observed.condition, .partial)

        #if os(iOS) && !SWIFT_PACKAGE
        let wire = try f.wire(condition: .partial)
        let reader = AppDetailEntryReader(load: { _ in .current(wire) }, icon: { _ in nil })
        XCTAssertEqual(reader.entry(selection: f.opaqueFirst, at: f.wall).content,
            .selected(name: "First", status: .limited, icon: nil))
        XCTAssertEqual(AppDetailEntryReader(root: nil).entry(selection: f.opaqueFirst, at: f.wall).content, .unavailable)
        #endif
    }

    func testDeadlineAndMinimumRevisionPreserveTypedFailures() async throws {
        let f = try AppDetailFixture()
        let port = DetailReadPort(try f.projection())
        await expect(.staleGeneration) { _ = try await f.workflow(port).read(f.query(minimum: .init(rawValue: 5))) }
        let late = DetailReadPort(try f.projection(), beforeReturn: { f.clock.expire() })
        await expect(.deadlineExceeded) { _ = try await f.workflow(late).read(f.query()) }
        let before = DetailReadPort(try f.projection())
        await expect(.deadlineExceeded) { _ = try await f.workflow(before).read(f.query()) }
        let reads = await before.reads
        XCTAssertTrue(reads.isEmpty)
    }

    func testCancellationBeforeAndAfterOwnerReadReturnsNoProjection() async throws {
        let f = try AppDetailFixture()
        let before = DetailReadPort(try f.projection())
        let beforeWork = try f.query()
        let beforeTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await f.workflow(before).read(beforeWork)
        }
        await expect(.cancelled) { _ = try await beforeTask.value }
        let beforeReads = await before.reads
        XCTAssertTrue(beforeReads.isEmpty)

        let after = DetailReadPort(try f.projection(), beforeReturn: { withUnsafeCurrentTask { $0?.cancel() } })
        let afterTask = Task { try await f.workflow(after).read(f.query()) }
        await expect(.cancelled) { _ = try await afterTask.value }
        let effects = await after.effects
        XCTAssertEqual(effects, 0)
    }

    func testStorageFailureRedactsDetailsAndCreatesNoCleanupEffect() async throws {
        let f = try AppDetailFixture()
        let port = DetailReadPort(try f.projection(), failure: true)
        await expect(.unavailable) { _ = try await f.workflow(port).read(f.query()) }
        let effects = await port.effects
        XCTAssertEqual(effects, 0)

        #if os(iOS) && !SWIFT_PACKAGE
        let reader = AppDetailEntryReader(load: { _ in .unavailable(.malformed) }, icon: { _ in nil })
        XCTAssertEqual(reader.entry(selection: f.opaqueFirst, at: f.wall).content, .unavailable)
        #endif
    }

    func testExpiryTransitionUsesSelectedAppAndDoesNotRequestWork() async throws {
        let f = try AppDetailFixture()
        let port = DetailReadPort(try f.projection())
        let application = try await f.workflow(port).read(f.query(app: f.second))
        XCTAssertEqual(application.application.displayName.value, "Second")
        XCTAssertEqual(application.application.activity, .inactive)

        #if os(iOS) && !SWIFT_PACKAGE
        let wire = try f.wire()
        let reader = AppDetailEntryReader(load: { _ in .current(wire) }, icon: { _ in nil })
        let atExpiry = f.wall.addingTimeInterval(30)
        XCTAssertEqual(reader.entry(selection: f.opaqueFirst, at: atExpiry).content,
            .selected(name: "First", status: .expired, icon: nil))
        XCTAssertEqual(reader.entry(selection: f.opaqueSecond, at: f.wall).content,
            .selected(name: "Second", status: .inactive, icon: nil))
        #endif
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do {
            try await call()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch let error as Failure {
            XCTAssertEqual(error.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("fixture-private-value"), file: file, line: line)
        } catch {
            XCTFail("Unexpected failure type", file: file, line: line)
        }
    }
}

private struct AppDetailFixture: Sendable {
    let clock = DetailClock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
    let first = InstalledAppID(UUID())
    let second = InstalledAppID(UUID())
    let opaqueFirst = UUID()
    let opaqueSecond = UUID()
    let context: WidgetProjectionContext

    init() throws {
        context = try .init(scope: .init(installationID: .init(UUID())), scopeGeneration: .init(rawValue: 1), generations: .init())
    }

    func query(app: InstalledAppID? = nil, minimum: ProjectionRevision? = nil,
               freshness: WidgetFreshnessRequirement = .allowStaleDisplay) throws -> WidgetQuery {
        try .init(requestID: .init(UUID()), context: context, kind: .appDetail, instance: .init(rawValue: UUID()),
            selectedInstalledApplicationID: app ?? first, minimumRevision: minimum, freshnessRequirement: freshness, deadline: deadline)
    }

    func projection(context: WidgetProjectionContext? = nil, condition: WidgetProjectionCondition = .current) throws -> WidgetProjection {
        func row(_ identity: InstalledAppID, _ name: String, _ activity: WidgetApplicationActivity) throws -> WidgetApplicationSnapshot {
            try .init(installedApplicationID: identity, key: .init(deviceID: .init(UUID()),
                effectiveBundleID: .init("example.fixture-private-value.\(name.lowercased())")),
                revision: .init(rawValue: 1), displayName: .init(name), expiresAt: wall.addingTimeInterval(30),
                activity: activity, updateStatus: .unknown)
        }
        return try .init(identity: .init(revision: .init(rawValue: 4), schemaVersion: WidgetProjection.currentSchemaVersion),
            context: context ?? self.context, generatedAt: wall, expiresAt: wall.addingTimeInterval(60), condition: condition,
            applications: [row(first, "First", .active), row(second, "Second", .inactive)], operations: [],
            refresh: .init(schedulingState: .notScheduled), supportedActions: [])
    }

    func workflow(_ port: DetailReadPort, now: Date? = nil) -> AppDetailWidgetProjection {
        .init(bridge: port, clock: clock, wallClock: { now ?? wall })
    }

    #if os(iOS) && !SWIFT_PACKAGE
    func wire(condition: WidgetProjectionDTO.Snapshot.Condition = .current) throws -> WidgetProjectionDTO.Snapshot {
        try .init(revision: 4, lastUpdated: wall, expiresAt: wall.addingTimeInterval(60), applications: [
            .init(id: opaqueFirst, displayName: "First", activity: .active, expirationDate: wall.addingTimeInterval(30)),
            .init(id: opaqueSecond, displayName: "Second", activity: .inactive, expirationDate: wall.addingTimeInterval(30))
        ], condition: condition)
    }
    #endif
}

private actor DetailReadPort: WidgetBridgePort {
    private let projection: WidgetProjection
    private let beforeReturn: @Sendable () -> Void
    private let failure: Bool
    private(set) var reads: [WidgetQuery] = []
    private(set) var effects = 0

    init(_ projection: WidgetProjection, failure: Bool = false, beforeReturn: @escaping @Sendable () -> Void = {}) {
        self.projection = projection
        self.failure = failure
        self.beforeReturn = beforeReturn
    }

    func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        reads.append(request)
        beforeReturn()
        if failure { throw NSError(domain: "fixture-private-value", code: 11) }
        return projection
    }

    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        effects += 1
        throw CancellationError()
    }

    func invalidate(_ reason: ProjectionInvalidation) async throws {
        effects += 1
        throw CancellationError()
    }

    func action(_ input: WidgetAction) async throws -> AppActionEnvelope {
        effects += 1
        throw CancellationError()
    }
}

private final class DetailClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var uptime: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: uptime) } }
    func expire() { lock.withLock { uptime = 21 } }
}

#if os(iOS) && !SWIFT_PACKAGE
@available(iOS 17.0, *)
private struct DetailConfigurationFixture: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Fixture app selection"
    func perform() async throws -> some IntentResult { .result() }
}
#endif
