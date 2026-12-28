import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTNTF0005Tests: XCTestCase {
    func testSchedulesThreeFutureHostMilestonesWithExactSubjectAndStableReplay() async throws {
        let f = try ExpiryFixture()
        let projection = try await f.projection()
        let replay = try await f.projection()
        XCTAssertEqual(projection, replay)
        XCTAssertEqual(projection.requests.map(\.kind), [.expiration24Hours, .expiration6Hours, .expirationAtExpiry])
        XCTAssertEqual(projection.requests.map(\.schedule.fireAt), [f.expiry.addingTimeInterval(-86_400),
            f.expiry.addingTimeInterval(-21_600), f.expiry])
        for request in projection.requests {
            XCTAssertEqual(request.id.subjectID, .installedApplication(f.hostID))
            XCTAssertEqual(request.routingIntent, .installedApplication(f.hostID))
            XCTAssertEqual(request.context, f.context)
            guard case .installedApplication(let binding) = request.subject else { return XCTFail("Missing host binding") }
            XCTAssertEqual(binding.key, f.slot)
            XCTAssertEqual(binding.revision.rawValue, 1)
        }
        let system = ExpirySystem(projection)
        let adapter = try f.adapter(system)
        let first = try await adapter.reconcile(projection)
        let again = try await adapter.reconcile(replay)
        XCTAssertEqual(first, again)
        try again.validate(for: projection)
        XCTAssertTrue(again.items.allSatisfy {
            $0.outcome == .scheduled(.init(level: .serviceAcknowledged)) && $0.delivery == .unobserved
        })
        let scheduled = await system.state()
        XCTAssertEqual(scheduled.dates.count, 3)
        XCTAssertEqual(Set(scheduled.dates.values), Set(projection.requests.map(\.schedule.fireAt)))
    }

    func testClockChangesSkipEqualAndPastMilestonesAtPlanningAndReconciliation() async throws {
        let f = try ExpiryFixture()
        let original = try await f.projection()
        let system = ExpirySystem(original)
        _ = try await f.adapter(system).reconcile(original)

        let later = f.expiry.addingTimeInterval(-21_600)
        let atSixHours = try await f.projection(now: later)
        XCTAssertEqual(atSixHours.requests.map(\.kind), [.expirationAtExpiry])
        let earlier = try await f.projection(now: f.expiry.addingTimeInterval(-2 * 86_400))
        XCTAssertEqual(earlier.requests.map(\.kind), original.requests.map(\.kind))
        let receipt = try await f.adapter(system, now: later).reconcile(original)
        XCTAssertEqual(receipt.items.map(\.outcome), [.expired, .expired, .scheduled(.init(level: .serviceAcknowledged))])
        let scheduled = await system.state()
        XCTAssertEqual(Array(scheduled.dates.values), [f.expiry])
    }

    func testRefreshedDateReplacesOldGenerationAndLeavesOtherScopesAlone() async throws {
        let f = try ExpiryFixture()
        let unrelated = try ExpiryFixture()
        let original = try await f.projection()
        let foreign = try await unrelated.projection()
        let system = ExpirySystem(original)
        let adapter = try f.adapter(system)
        _ = try await adapter.reconcile(original)
        let previous = await system.state()
        await system.setCurrent(foreign)
        _ = try await unrelated.adapter(system).reconcile(foreign)
        let combined = await system.state()

        let refreshed = f.expiry.addingTimeInterval(86_400)
        let next = try await f.projection(generation: 2, expiry: refreshed)
        await system.setCurrent(next)
        _ = try await adapter.reconcile(next)
        let actual = await system.state()
        XCTAssertEqual(actual.dates.count, 6)
        XCTAssertTrue(Set(actual.dates.keys).isDisjoint(with: previous.dates.keys))
        for (id, date) in combined.dates where previous.dates[id] == nil {
            XCTAssertEqual(actual.dates[id], date)
        }
        XCTAssertEqual(Set(actual.dates.values.filter { $0 >= refreshed.addingTimeInterval(-21_600) }),
            [refreshed.addingTimeInterval(-21_600), refreshed])
        await expect(.staleGeneration) { _ = try await adapter.reconcile(original) }
        let afterStale = await system.state()
        XCTAssertEqual(actual.dates, afterStale.dates)
    }

    func testMissingAndExpiredHostRevokeOnlyTheirOwnPendingItems() async throws {
        let f = try ExpiryFixture()
        let projection = try await f.projection()
        let system = ExpirySystem(projection)
        let adapter = try f.adapter(system)
        _ = try await adapter.reconcile(projection)
        let revoke = try await f.prepare(context: f.context(generation: 2), revision: 2,
            read: { request, _ in (request, nil) })
        XCTAssertTrue(revoke.requests.isEmpty)
        let expired = try await f.projection(generation: 2, now: f.expiry)
        XCTAssertTrue(expired.requests.isEmpty)
        await system.setCurrent(revoke)
        let receipt = try await adapter.reconcile(revoke)
        XCTAssertTrue(receipt.items.isEmpty)
        let state = await system.state()
        XCTAssertTrue(state.dates.isEmpty)
        XCTAssertEqual(state.removed.count, 3)
    }

    func testFreshDeniedPermissionRemovesPendingWithoutAnyAdditionalSubmissions() async throws {
        let f = try ExpiryFixture()
        let projection = try await f.projection()
        let system = ExpirySystem(projection)
        let adapter = try f.adapter(system)
        _ = try await adapter.reconcile(projection)
        await system.deny()
        let denied = try await adapter.reconcile(projection)
        XCTAssertTrue(projection.authorization.canScheduleAlerts)
        XCTAssertEqual(denied.items.map(\.outcome), [.notAuthorized, .notAuthorized, .notAuthorized])
        let state = await system.state()
        XCTAssertEqual(state.submissions, 3)
        XCTAssertEqual(state.observations, 2)
        XCTAssertTrue(state.dates.isEmpty)
    }

    func testOtherInstalledAppAndForeignScopeAreRejectedBeforeEffects() async throws {
        let f = try ExpiryFixture()
        let otherApp = try f.record(hostID: .init(UUID()))
        await expect(.staleGeneration) {
            _ = try await f.prepare(context: f.context, read: { request, _ in (request, otherApp) })
        }
        let foreign = try await ExpiryFixture().projection()
        let system = ExpirySystem(foreign)
        let adapter = try f.adapter(system)
        await expect(.invalidInput) { _ = try await adapter.reconcile(foreign) }
        let state = await system.state()
        XCTAssertEqual(state.observations, 0)
        XCTAssertEqual(state.submissions, 0)
    }

    func testRecordChangedDuringAuthorizationCannotPublishMixedRevision() async throws {
        let f = try ExpiryFixture()
        let system = ExpirySystem(try await f.projection())
        let oldRecord = try f.record()
        let newRecord = try f.record(revision: 2, expiry: f.expiry.addingTimeInterval(60))
        await system.setRecord(oldRecord)
        await expect(.staleGeneration) {
            _ = try await f.prepare(context: f.context,
                read: { request, _ in (request, await system.readRecord()) },
                authorize: { request in
                    await system.setRecord(newRecord)
                    return try ExpiryFixture.permission(request)
                })
        }
    }

    func testUncertainSubmissionPreservesLastGoodAndRequiresReconciliation() async throws {
        let f = try ExpiryFixture()
        let original = try await f.projection()
        let system = ExpirySystem(original)
        let adapter = try f.adapter(system)
        _ = try await adapter.reconcile(original)
        let previous = await system.state()
        let next = try await f.projection(generation: 2, expiry: f.expiry.addingTimeInterval(3600))
        await system.setCurrent(next)
        await system.loseNextAcknowledgment()
        let failure = await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await adapter.reconcile(next)
        }
        XCTAssertEqual(failure?.recoveryAction, .reconcileEffect)
        let uncertain = await system.state()
        XCTAssertEqual(uncertain.submissions, 4)
        XCTAssertTrue(uncertain.removed.isEmpty)
        for (identifier, date) in previous.dates { XCTAssertEqual(uncertain.dates[identifier], date) }

        _ = try await adapter.reconcile(next)
        let recovered = await system.state()
        XCTAssertEqual(recovered.dates.count, 3)
        XCTAssertTrue(Set(recovered.dates.keys).isDisjoint(with: previous.dates.keys))
    }

    func testRemovalWithoutReadbackRemainsUnknown() async throws {
        let f = try ExpiryFixture()
        let original = try await f.projection()
        let system = ExpirySystem(original)
        let adapter = try f.adapter(system)
        _ = try await adapter.reconcile(original)
        let revoke = try await f.projection(generation: 2, now: f.expiry)
        await system.setCurrent(revoke)
        await system.loseRemoval()
        await expect(.unknownOutcome, certainty: .unknown) { _ = try await adapter.reconcile(revoke) }
        let unchanged = await system.state()
        XCTAssertEqual(unchanged.dates.count, 3)
    }

    func testExpiredDeadlinePreventsReadingOrScheduling() async throws {
        let f = try ExpiryFixture()
        await expect(.deadlineExceeded) {
            _ = try await f.prepare(context: f.context, deadline: .init(instant: ExpiryClock().now()),
                read: { _, _ in throw ExpiryProbeError.unexpectedCall })
        }
        let projection = try await f.projection()
        let system = ExpirySystem(projection)
        let lateClock = ExpiryClock(nanoseconds: projection.deadline.instant.uptimeNanoseconds)
        let adapter = try f.adapter(system, clock: lateClock)
        await expect(.deadlineExceeded) { _ = try await adapter.reconcile(projection) }
        let state = await system.state()
        XCTAssertEqual(state.submissions, 0)
        XCTAssertEqual(state.observations, 0)
    }

    func testCancellationAfterReadPreventsProjectionAndBeforeSubmissionPreventsEffects() async throws {
        let f = try ExpiryFixture()
        let record = try f.record()
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                try await f.prepare(context: f.context, read: { request, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return (request, record)
                })
            }.value
        }
        let original = try await f.projection()
        let system = ExpirySystem(original)
        await system.cancelOnObservation()
        let adapter = try f.adapter(system)
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task { try await adapter.reconcile(original) }.value
        }
        let state = await system.state()
        XCTAssertEqual(state.observations, 1)
        XCTAssertEqual(state.submissions, 0)
        XCTAssertTrue(state.removed.isEmpty)
    }

    func testRedactedProjectionOSIdentifiersAndTypedFailure() async throws {
        let f = try ExpiryFixture()
        let projection = try await f.projection()
        let system = ExpirySystem(projection)
        let adapter = try f.adapter(system)
        let receipt = try await adapter.reconcile(projection)
        let state = await system.state()
        await system.loseNextAcknowledgment()
        let failure = await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await adapter.reconcile(projection)
        }
        let diagnostics = [
            String(describing: projection), String(reflecting: projection), String(reflecting: projection.requests),
            String(reflecting: receipt), String(describing: failure), String(reflecting: failure)
        ] + Array(state.dates.keys)
        for text in diagnostics {
            XCTAssertFalse(text.contains(f.slot.effectiveBundleID.rawValue))
            XCTAssertFalse(text.contains(f.hostID.rawValue.uuidString))
            XCTAssertFalse(text.contains(f.context.scope.installationID.rawValue.uuidString))
            XCTAssertFalse(text.contains(f.slot.deviceID.rawValue.uuidString))
            XCTAssertFalse(text.contains("PRIVATE_NOTIFICATION_DAEMON"))
        }
    }

    @discardableResult
    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable,
                        file: StaticString = #filePath, line: UInt = #line,
                        _ action: () async throws -> Void) async -> Failure? {
        do {
            try await action()
            XCTFail("Expected failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
            return failure
        } catch {
            XCTFail("Unexpected failure type", file: file, line: line)
        }
        return nil
    }
}

private struct ExpiryFixture: Sendable {
    let hostID = InstalledAppID(UUID())
    let requestID = RequestID(UUID())
    let slot: InstalledApplicationKey
    let context: NotificationContext
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let expiry = Date(timeIntervalSince1970: 1_800_172_800)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 50))

    init() throws {
        slot = .init(deviceID: .init(UUID()), effectiveBundleID: .init("example.private-expiration-host"))
        context = try .init(scope: .init(installationID: .init(UUID()), deviceID: slot.deviceID, appID: .installed(slot)),
            generations: .init(device: .init(rawValue: 1)), notificationGeneration: .init(rawValue: 1))
    }

    func context(generation: UInt64) throws -> NotificationContext {
        try .init(scope: context.scope, generations: context.generations, notificationGeneration: .init(rawValue: generation))
    }

    func record(hostID: InstalledAppID? = nil, revision: UInt64 = 1, expiry: Date? = nil) throws
        -> InstalledApplicationRecord {
        try .init(installedApplicationID: hostID ?? self.hostID, key: slot, revision: .init(rawValue: revision),
            scope: context.scope, mainBundlePath: .init(rawValue: "Payload/Host.app"),
            originalMainBundleID: .init("example.fixture-host"), extensions: [], profileBindings: [], version: "1.0",
            installedAt: now, expiresAt: expiry ?? self.expiry, activity: .active, evidence: .init(level: .independentlyObserved))
    }

    func projection(generation: UInt64 = 1, expiry: Date? = nil, now: Date? = nil) async throws -> NotificationProjection {
        let record = try record(revision: generation, expiry: expiry)
        return try await prepare(context: context(generation: generation), revision: generation, now: now,
            read: { request, _ in (request, record) })
    }

    func prepare(context: NotificationContext, revision: UInt64 = 1, now: Date? = nil, deadline: MonotonicDeadline? = nil,
                 read: @escaping ExpirationWarningMilestones.ReadCurrent,
                 authorize: @escaping @Sendable (AuthorizationRequest) async throws -> AuthorizationObservation = {
                     try ExpiryFixture.permission($0)
                 }) async throws -> NotificationProjection {
        try await ExpirationWarningMilestones(hostID: hostID, hostKey: slot, clock: ExpiryClock(),
            wallClock: { now ?? self.now }, readCurrent: read, authorize: authorize)
            .prepare(context: context, revision: .init(rawValue: revision), requestID: requestID, deadline: deadline ?? self.deadline)
    }

    func adapter(_ system: ExpirySystem, now: Date? = nil, clock: ExpiryClock = ExpiryClock()) throws -> NotificationScheduleAdapter {
        try .init(hostID: hostID, scope: context.scope, clock: clock, wallClock: { now ?? self.now },
            isCurrent: { await system.isCurrent($0) }, observe: { try await system.permission($0) },
            pending: { await system.pending() }, enqueue: { try await system.enqueue($0, $1, $2) },
            remove: { await system.remove($0) })
    }

    static func permission(_ request: AuthorizationRequest, denied: Bool = false) throws -> AuthorizationObservation {
        try .init(requestID: request.requestID, context: request.context, status: denied ? .denied : .authorized,
            permissions: denied ? [] : [.alert], observedAt: ExpiryClock().now(), evidence: .init(level: .independentlyObserved))
    }
}

private struct ExpiryClock: MonotonicClock {
    var nanoseconds: UInt64 = 10
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: nanoseconds) }
}

private enum ExpiryProbeError: Error {
    case lostReply(String)
    case unexpectedCall
}

private actor ExpirySystem {
    private var current: NotificationProjection
    private var record: InstalledApplicationRecord?
    private var dates: [String: Date] = [:]
    private var submissions = 0
    private var observations = 0
    private var removed: [String] = []
    private var denied = false
    private var cancel = false
    private var loseAcknowledgment = false
    private var ignoreRemoval = false

    init(_ initial: NotificationProjection) { current = initial }
    func setCurrent(_ projection: NotificationProjection) { current = projection }
    func isCurrent(_ projection: NotificationProjection) -> Bool { current == projection }
    func setRecord(_ new: InstalledApplicationRecord) { record = new }
    func readRecord() -> InstalledApplicationRecord? { record }
    func pending() -> Set<String> { Set(dates.keys) }
    func deny() { denied = true }
    func cancelOnObservation() { cancel = true }
    func loseNextAcknowledgment() { loseAcknowledgment = true }
    func loseRemoval() { ignoreRemoval = true }

    func permission(_ request: AuthorizationRequest) throws -> AuthorizationObservation {
        observations += 1
        if cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return try ExpiryFixture.permission(request, denied: denied)
    }

    func enqueue(_ id: String, _ copy: NotificationCopy, _ date: Date) throws -> Bool {
        guard copy.category == .expirationWarning else { throw ExpiryProbeError.unexpectedCall }
        submissions += 1
        dates[id] = date
        if loseAcknowledgment {
            loseAcknowledgment = false
            throw ExpiryProbeError.lostReply("PRIVATE_NOTIFICATION_DAEMON")
        }
        return true
    }

    func remove(_ ids: [String]) {
        removed.append(contentsOf: ids)
        if !ignoreRemoval {
            for id in ids { dates.removeValue(forKey: id) }
        }
    }

    func state() -> (dates: [String: Date], removed: [String], submissions: Int, observations: Int) {
        (dates, removed, submissions, observations)
    }
}
