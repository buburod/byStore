import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest
#if os(iOS)
import UIKit
#endif

@MainActor
final class BSTBGD0008Tests: XCTestCase {
    func testDefaultEnabledForOneOperationAndRestoresOriginalValue() async throws {
        let f = try IdleTimerFixture()
        let timer = FixtureIdleTimer(initial: false)
        let manager = f.manager(timer.adapter)
        let outcome = await manager.run(in: f.context, deadline: f.deadline) {
            XCTAssertTrue(timer.disabled)
            return 7
        }
        XCTAssertEqual(try outcome.result.get(), 7)
        XCTAssertNil(outcome.idleTimerFailure)
        XCTAssertNil(outcome.restorationFailure)
        XCTAssertFalse(timer.disabled)
        XCTAssertEqual(timer.writes, [true, false])
    }

    func testDisabledPreferenceDoesNotReadOrChangeSystemTimer() async throws {
        let f = try IdleTimerFixture(enabled: false)
        let timer = FixtureIdleTimer(initial: false)
        let outcome = await f.manager(timer.adapter).run(in: f.context, deadline: f.deadline) { 5 }
        XCTAssertEqual(try outcome.result.get(), 5)
        XCTAssertEqual(timer.reads, 0)
        XCTAssertTrue(timer.writes.isEmpty)
    }

    func testExistingDisabledTimerRemainsOwnedByItsOriginalHolder() async throws {
        let f = try IdleTimerFixture()
        let timer = FixtureIdleTimer(initial: true)
        let outcome = await f.manager(timer.adapter).run(in: f.context, deadline: f.deadline) {
            XCTAssertTrue(timer.disabled)
            return 1
        }
        XCTAssertEqual(try outcome.result.get(), 1)
        XCTAssertTrue(timer.disabled)
        XCTAssertTrue(timer.writes.isEmpty)
    }

    func testNestedEarlyExceptionDoesNotRestoreUntilLastOwnerFinishes() async throws {
        let f = try IdleTimerFixture()
        let timer = FixtureIdleTimer(initial: false)
        let manager = f.manager(timer.adapter)
        let child = try f.makeContext()
        let outcome = await manager.run(in: f.context, deadline: f.deadline) {
            let nested: IdleTimerManagement.Outcome<Int> = await manager.run(in: child, deadline: f.deadline) {
                XCTAssertTrue(timer.disabled)
                throw f.failure(.backendFailure, operation: child.operationID)
            }
            XCTAssertEqual(nested.result.failureValue?.code, .backendFailure)
            XCTAssertNil(nested.restorationFailure)
            XCTAssertThrowsError(try manager.retryRestoration())
            XCTAssertTrue(timer.disabled)
            XCTAssertEqual(timer.writes, [true])
            return 18
        }
        XCTAssertEqual(try outcome.result.get(), 18)
        XCTAssertEqual(timer.writes, [true, false])
    }

    func testStalePolicyOrGenerationAndExpiredContextCannotBorrowTimer() async throws {
        let f = try IdleTimerFixture()
        let timer = FixtureIdleTimer(initial: false)
        let manager = f.manager(timer.adapter)
        let staleRevision = try f.makeContext(revision: 3)
        let staleDevice = try f.makeContext(generations: .init(device: .init(rawValue: 9)))
        for context in [staleRevision, staleDevice] {
            let outcome = await manager.run(in: context, deadline: f.deadline) {
                XCTFail("Stale scope cannot start work")
                return 1
            }
            XCTAssertEqual(outcome.result.failureValue?.code, .staleGeneration)
        }
        let expired = await manager.run(in: f.context, deadline: .init(instant: f.clock.now())) {
            XCTFail("Expired context cannot start work")
            return 1
        }
        XCTAssertEqual(expired.result.failureValue?.code, .deadlineExceeded)
        XCTAssertTrue(timer.writes.isEmpty)
        XCTAssertEqual(timer.reads, 0)
    }

    func testCancellationInTheOperationStillRestoresTheTimer() async throws {
        let f = try IdleTimerFixture()
        let timer = FixtureIdleTimer(initial: false)
        let manager = f.manager(timer.adapter)
        let task = Task {
            let outcome: IdleTimerManagement.Outcome<Int> = await manager.run(in: f.context, deadline: f.deadline) {
                XCTAssertTrue(timer.disabled)
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
                return 1
            }
            return outcome
        }
        let outcome = await task.value
        XCTAssertEqual(outcome.result.failureValue?.code, .cancelled)
        XCTAssertNil(outcome.restorationFailure)
        XCTAssertFalse(timer.disabled)
        XCTAssertEqual(timer.writes, [true, false])
    }

    func testFailedRestorationPreservesPrimaryErrorAndCanBeRetried() async throws {
        let f = try IdleTimerFixture()
        let timer = FixtureIdleTimer(initial: false)
        timer.rejectRestore = true
        let manager = f.manager(timer.adapter)
        let outcome: IdleTimerManagement.Outcome<Int> = await manager.run(in: f.context, deadline: f.deadline) {
            throw f.failure(.backendFailure, operation: f.context.operationID)
        }
        XCTAssertEqual(outcome.result.failureValue?.code, .backendFailure)
        XCTAssertEqual(outcome.restorationFailure?.phase, .cleaning)
        XCTAssertEqual(outcome.restorationFailure?.effectCertainty, .unknown)
        XCTAssertTrue(timer.disabled)
        XCTAssertFalse(String(reflecting: outcome.restorationFailure).contains(FixtureIdleTimer.sentinel))
        timer.rejectRestore = false
        try manager.retryRestoration()
        try manager.retryRestoration()
        XCTAssertFalse(timer.disabled)
        XCTAssertEqual(timer.writes, [true, false, false])
    }

    func testAcquisitionErrorAfterChangingTimerIsRestoredWithoutLosingOperationResult() async throws {
        let f = try IdleTimerFixture()
        let timer = FixtureIdleTimer(initial: false)
        timer.rejectAcquisitionAfterWrite = true
        let manager = f.manager(timer.adapter)
        let outcome = await manager.run(in: f.context, deadline: f.deadline) {
            XCTAssertFalse(timer.disabled)
            return 15
        }
        XCTAssertEqual(try outcome.result.get(), 15)
        XCTAssertEqual(outcome.idleTimerFailure?.code, .unavailable)
        XCTAssertNil(outcome.restorationFailure)
        XCTAssertEqual(timer.writes, [true, false])
    }

    func testHostingAdapterRestoresItsOriginalValue() async throws {
        let f = try IdleTimerFixture()
        #if os(iOS)
        let adapter = IdleTimerAdapter(application: UIApplication.shared)
        #else
        let adapter = FixtureIdleTimer(initial: false).adapter
        #endif
        let before = try adapter.isDisabled()
        let outcome = await f.manager(adapter).run(in: f.context, deadline: f.deadline) {
            XCTAssertTrue(try adapter.isDisabled())
            return 11
        }
        XCTAssertEqual(try outcome.result.get(), 11)
        XCTAssertNil(outcome.restorationFailure)
        XCTAssertEqual(try adapter.isDisabled(), before)
    }
}

private struct IdleTimerFixture: Sendable {
    let scope: Scope
    let generations = ContextGenerations(device: .init(rawValue: 2))
    let wallTime = Date(timeIntervalSince1970: 1_900_000_000)
    let clock = IdleFixtureClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
    let configuration: M14BackgroundConfiguration
    let context: FrozenContext

    init(enabled: Bool? = nil) throws {
        scope = try Scope(installationID: .init(UUID()), deviceID: .init(UUID()))
        let settingsScope = try SettingScope(identity: Scope(installationID: scope.installationID))
        var rows: [ConfigurationSetting] = []
        if let enabled {
            rows.append(ConfigurationSetting(identity: .init(id: try SettingID(M14Settings.idleTimeoutDisableEnabledSettingID),
                scope: settingsScope), value: SettingValue(boolean: enabled), businessOwner: .background))
        }
        let snapshot = try ConfigSnapshot(id: .init(scope: settingsScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: .init(rawValue: 2)), scope: settingsScope, settings: rows)
        configuration = try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: settingsScope)
        context = try FrozenContext(operationID: .init(UUID()), scope: scope, configurationRevision: configuration.revision,
            generations: generations, deadline: .init(instant: wallTime.addingTimeInterval(60)), interactionPolicy: .foreground)
    }

    func makeContext(revision: UInt64 = 2, generations: ContextGenerations? = nil) throws -> FrozenContext {
        try FrozenContext(operationID: .init(UUID()), scope: scope, configurationRevision: .init(rawValue: revision),
            generations: generations ?? self.generations, deadline: context.deadline, interactionPolicy: .foreground)
    }

    @MainActor
    func manager(_ adapter: IdleTimerAdapter) -> IdleTimerManagement {
        IdleTimerManagement(installationID: scope.installationID, clock: clock, wallClock: { wallTime },
            readPolicy: { _ in .init(configuration: configuration, scope: scope, generations: generations) },
            readTimer: { try adapter.isDisabled() }, writeTimer: { try adapter.setDisabled($0) })
    }

    func failure(_ code: FailureCode, operation: OperationID) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: operation, scope: scope)
    }
}

private struct IdleFixtureClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

@MainActor
private final class FixtureIdleTimer {
    static let sentinel = "synthetic-private-idle-timer-error"
    private(set) var disabled: Bool
    private(set) var reads = 0
    private(set) var writes: [Bool] = []
    var rejectRestore = false
    var rejectAcquisitionAfterWrite = false

    init(initial: Bool) { disabled = initial }

    var adapter: IdleTimerAdapter {
        IdleTimerAdapter(read: { self.reads += 1; return self.disabled }, write: { value in
            self.writes.append(value)
            if !value && self.rejectRestore { throw NSError(domain: Self.sentinel, code: 1) }
            self.disabled = value
            if value && self.rejectAcquisitionAfterWrite { throw NSError(domain: Self.sentinel, code: 2) }
        })
    }
}

private extension Result where Failure == ByStoreDomain.Failure {
    var failureValue: Failure? {
        guard case .failure(let value) = self else { return nil }
        return value
    }
}
