import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTBGD0003Tests: XCTestCase {
    func testSixHourBoundaryExpiryOrderAndExactSelfIsLast() async throws {
        let f = try EligibilityFixture()
        let early = try f.record("early", age: 23_000, expiry: 100)
        let late = try f.record("late", age: 24_000, expiry: 200)
        let own = try f.record("self", age: 25_000, expiry: 20)
        let boundary = try f.record("boundary", age: 21_600, expiry: 130)
        let inactive = try f.record("inactive", age: 25_000, expiry: 110, activity: .inactive)
        let missingDate = try f.record("no-date", age: nil, expiry: nil)
        let snapshot = f.snapshot([own, late, boundary, missingDate, inactive, early], own: own.installedApplicationID)
        let selector = f.selector(read: { _ in snapshot }, observe: { apps, _, _, _ in
            XCTAssertEqual(apps.map(\.installedApplicationID), [early.installedApplicationID, late.installedApplicationID, own.installedApplicationID])
            return apps.map { f.observation($0) }
        })
        let selected = try await f.select(selector)
        XCTAssertEqual(selected.headlessEligibleApplications.map(\.installedApplicationID),
                       [early.installedApplicationID, late.installedApplicationID, own.installedApplicationID])
        let reasons = Dictionary(uniqueKeysWithValues: selected.candidates.map { ($0.application.installedApplicationID, $0.reason) })
        XCTAssertEqual(reasons[boundary.installedApplicationID], .notDue)
        XCTAssertEqual(reasons[inactive.installedApplicationID], .notDue)
        XCTAssertEqual(reasons[missingDate.installedApplicationID], .requiresForeground)
        XCTAssertEqual(selected.candidates.first?.lastRefreshAgeNanoseconds, 23_000_000_000_000)
        try selected.validate(currentScope: f.scope, currentGenerations: f.generations,
            currentInstalledRevisions: Dictionary(uniqueKeysWithValues: snapshot.applications.map { ($0.installedApplicationID, $0.revision) }),
            at: f.clock.now())
    }

    func testSilentObserverAndRunningAppAreNeverHeadlessCandidates() async throws {
        let f = try EligibilityFixture()
        let silent = try f.record("running-without-response")
        let known = try f.record("observed-running")
        let snapshot = f.snapshot([silent, known])
        let selector = f.selector(read: { _ in snapshot }, observe: { apps, _, _, _ in
            let running = try XCTUnwrap(apps.first { $0.installedApplicationID == known.installedApplicationID })
            return [f.observation(running, process: .running)]
        })
        let selected = try await f.select(selector)
        XCTAssertTrue(selected.headlessEligibleApplications.isEmpty)
        let reasons = Dictionary(uniqueKeysWithValues: selected.candidates.map { ($0.application.installedApplicationID, $0.reason) })
        XCTAssertEqual(reasons[silent.installedApplicationID], .requiresForeground)
        XCTAssertEqual(reasons[known.installedApplicationID], .alreadyRunning)
        XCTAssertFalse(String(reflecting: selected).contains("running-without-response"))
    }

    func testAcknowledgementOrUnknownPresenceCannotProveStopped() async throws {
        let f = try EligibilityFixture()
        let acknowledged = try f.record("ack")
        let missing = try f.record("unknown-presence")
        let snapshot = f.snapshot([acknowledged, missing])
        let selector = f.selector(read: { _ in snapshot }, observe: { apps, _, _, _ in
            apps.map { application in
                application.installedApplicationID == acknowledged.installedApplicationID
                    ? f.observation(application, level: .serviceAcknowledged)
                    : f.observation(application, presence: .unknown)
            }
        })
        let selection = try await f.select(selector)
        XCTAssertTrue(selection.headlessEligibleApplications.isEmpty)
        XCTAssertEqual(selection.candidates.map(\.reason), [.requiresForeground, .requiresForeground])
    }

    func testDisabledPolicyDoesNotStartRuntimeObservation() async throws {
        let f = try EligibilityFixture(enabled: false)
        let snapshot = f.snapshot([try f.record("active")])
        let selector = f.selector(read: { _ in snapshot }, observe: { _, _, _, _ in
            XCTFail("Disabled policy must not probe")
            return []
        })
        let result = try await f.select(selector)
        XCTAssertEqual(result.candidates.map(\.reason), [.policyDisabled])
        XCTAssertTrue(result.headlessEligibleApplications.isEmpty)
    }

    func testInstalledRevisionChangeDuringObservationRejectsTheWholeSelection() async throws {
        let f = try EligibilityFixture()
        let record = try f.record("revision")
        let revised = try f.record("revision", id: record.installedApplicationID, revision: 3)
        let state = SelectionSnapshotState(f.snapshot([record]))
        let selector = f.selector(read: { _ in await state.value }, observe: { apps, _, _, _ in
            await state.replace(f.snapshot([revised]))
            return apps.map { f.observation($0) }
        })
        await expect(.staleGeneration) { _ = try await f.select(selector) }
    }

    func testRejectsForeignScopeDuplicateRecordsAndOverLimitInput() async throws {
        let f = try EligibilityFixture()
        let record = try f.record("same")
        let foreign = try EligibilityFixture()
        let other = try foreign.record("foreign")
        for (snapshot, code) in [(f.snapshot([record, record]), FailureCode.invalidInput),
                                  (f.snapshot(Array(repeating: record, count: 101)), .invalidInput),
                                  (f.snapshot([other]), .staleGeneration)] {
            let selector = f.selector(read: { _ in snapshot }, observe: { _, _, _, _ in
                XCTFail("Invalid records must be rejected before observation")
                return []
            })
            await expect(code) { _ = try await f.select(selector) }
        }
    }

    func testObserverDeadlineAndCancellationDoNotTurnMissingProofIntoPermission() async throws {
        let f = try EligibilityFixture()
        let snapshot = f.snapshot([try f.record("eligible-by-age")])
        let timedOut = f.selector(read: { _ in snapshot }, observe: { apps, _, _, deadline in
            f.clock.set(deadline.instant)
            return apps.map { f.observation($0) }
        })
        let selection = try await f.select(timedOut)
        XCTAssertEqual(selection.candidates.map(\.reason), [.requiresForeground])
        let cancelled = f.selector(read: { _ in snapshot }, observe: { _, _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        })
        let task = Task {
            await expect(.cancelled) { _ = try await f.select(cancelled) }
        }
        await task.value
    }

    func testWrongObserverProvenanceAndRedactedStorageFailureReject() async throws {
        let f = try EligibilityFixture()
        let foreign = try EligibilityFixture()
        let snapshot = f.snapshot([try f.record("private-bundle")])
        let wrongObserver = f.selector(read: { _ in snapshot }, observe: { apps, _, _, _ in
            apps.map { foreign.observation($0) }
        })
        await expect(.staleGeneration) { _ = try await f.select(wrongObserver) }
        let sentinel = "synthetic-private-reader-error"
        let failedRead = f.selector(read: { _ in throw NSError(domain: sentinel, code: 10) }, observe: { _, _, _, _ in
            XCTFail("A failed read cannot probe processes")
            return []
        })
        do { _ = try await f.select(failedRead); XCTFail("Expected storage failure") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertFalse(String(describing: failure).contains(sentinel))
            XCTAssertFalse(String(reflecting: failure).contains(f.scope.installationID.rawValue.uuidString))
        }
    }

    func testMissingDeviceOrGenerationDoesNotRequestAnOwnerSnapshot() async throws {
        let f = try EligibilityFixture()
        let global = try Scope(installationID: f.scope.installationID)
        let selector = f.selector(read: { _ in
            XCTFail("Unbound trigger must be refused before the installed-app read")
            return f.snapshot([])
        }, observe: { _, _, _, _ in
            XCTFail("Unbound trigger must not probe processes")
            return []
        })
        for scope in [global, f.scope] {
            let trigger = try BackgroundTrigger(id: .init(UUID()), source: .fetch, scope: scope,
                generations: ContextGenerations(), deadline: f.trigger.deadline, completionToken: BackgroundCompletionToken())
            await expect(.invalidInput) {
                _ = try await selector.select(trigger, configurationRevision: f.configuration.revision,
                                              interactionPolicy: .backgroundReadOnly)
            }
        }
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected typed selection failure") }
        catch let failure as Failure { XCTAssertEqual(failure.code, code) }
        catch { XCTFail("Unexpected error type") }
    }
}

private struct EligibilityFixture: Sendable {
    let scope: Scope
    let generations = ContextGenerations(device: .init(rawValue: 4))
    let wallTime = Date(timeIntervalSince1970: 1_900_000_000)
    let clock = SelectionClock()
    let trigger: BackgroundTrigger
    let configuration: M14BackgroundConfiguration

    init(enabled: Bool = true) throws {
        scope = try Scope(installationID: .init(UUID()), deviceID: .init(UUID()))
        trigger = try BackgroundTrigger(id: .init(UUID()), source: .fetch, scope: scope, generations: generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 10_000_000_000)), completionToken: BackgroundCompletionToken())
        let settingScope = try SettingScope(identity: Scope(installationID: scope.installationID))
        let setting = ConfigurationSetting(identity: .init(id: try SettingID(M14Settings.backgroundRefreshEnabledSettingID), scope: settingScope),
            value: SettingValue(boolean: enabled), businessOwner: .background)
        let snapshot = try ConfigSnapshot(id: .init(scope: settingScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: .init(rawValue: 2)), scope: settingScope, settings: [setting])
        configuration = try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: settingScope)
    }

    func record(_ name: String, id: InstalledAppID = .init(UUID()), age: TimeInterval? = 24_000,
        expiry: TimeInterval? = 100, activity: InstalledApplicationActivity = .active, revision: UInt64 = 2)
        throws -> InstalledApplicationRecord {
        let bundle = "example.synthetic." + name
        let key = InstalledApplicationKey(deviceID: try XCTUnwrap(scope.deviceID), effectiveBundleID: .init(bundle))
        let appScope = try Scope(installationID: scope.installationID, deviceID: key.deviceID, appID: .installed(key))
        return try InstalledApplicationRecord(installedApplicationID: id, key: key, revision: .init(rawValue: revision),
            scope: appScope, mainBundlePath: .init(rawValue: "App.app"), originalMainBundleID: .init(bundle),
            extensions: [], profileBindings: [], version: "1.0", installedAt: wallTime.addingTimeInterval(-30_000),
            lastRefreshAt: age.map { wallTime.addingTimeInterval(-$0) }, expiresAt: expiry.map(wallTime.addingTimeInterval),
            activity: activity, evidence: .init(level: .independentlyObserved))
    }

    func snapshot(_ apps: [InstalledApplicationRecord], own: InstalledAppID? = nil) -> BackgroundEligibleAppSelection.Snapshot {
        .init(scope: scope, generations: generations, configuration: configuration, applications: apps, selfApplication: own)
    }

    func observation(_ app: InstalledApplicationRevisionBinding, process: BackgroundEligibleAppSelection.ProcessState = .notRunning,
        presence: InstalledApplicationPresence = .present, level: EvidenceLevel = .independentlyObserved)
        -> BackgroundEligibleAppSelection.RuntimeObservation {
        .init(application: app, scope: scope, generations: generations, observedAt: clock.now(),
              presence: presence, process: process, evidence: .init(level: level))
    }

    func selector(read: @escaping BackgroundEligibleAppSelection.Read, observe: @escaping BackgroundEligibleAppSelection.Observe)
        -> BackgroundEligibleAppSelection {
        .init(clock: clock, wallClock: { wallTime }, read: read, observe: observe)
    }

    func select(_ selector: BackgroundEligibleAppSelection) async throws -> BackgroundRefreshSelection {
        try await selector.select(trigger, configurationRevision: configuration.revision, interactionPolicy: .backgroundReadOnly)
    }
}

private actor SelectionSnapshotState {
    private(set) var value: BackgroundEligibleAppSelection.Snapshot
    init(_ value: BackgroundEligibleAppSelection.Snapshot) { self.value = value }
    func replace(_ replacement: BackgroundEligibleAppSelection.Snapshot) { value = replacement }
}

private final class SelectionClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: MonotonicInstant) { lock.withLock { instant = value } }
}
