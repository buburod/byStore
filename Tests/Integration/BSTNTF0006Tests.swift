@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTNTF0006Tests: XCTestCase {
    func testExpectedConnectivityAndEmptySelectionFailuresStaySilent() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        for suppression in [RefreshResultNotifications.Suppression.noConnection, .noVPN, .noInstalledApps] {
            let candidates: [(InstalledApplicationRevisionBinding, BackgroundEligibilityReason)]
                = suppression == .noInstalledApps ? [] : [(f.first, .eligible)]
            let result = try await f.deliver(p14, candidates: candidates, outcome: .failed(f.groupFailure, committed: []),
                suppression: suppression)
            XCTAssertTrue(result.0.refreshed.isEmpty)
            XCTAssertNil(result.1)
        }
        let state = await p14.state()
        XCTAssertEqual(state.reads, 0)
        XCTAssertTrue(state.projections.isEmpty)
    }

    func testPartialBatchPreservesExactPerAppResultsAndSkipsRunningApp() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        let failed = try f.failure(f.second)
        let candidates: [(InstalledApplicationRevisionBinding, BackgroundEligibilityReason)] =
            [(f.running, .alreadyRunning), (f.second, .eligible), (f.first, .eligible)]
        let result = try await f.deliver(p14, candidates: candidates,
            outcome: .failed(f.groupFailure, committed: [f.work(f.first)]), failures: [failed])
        XCTAssertEqual(result.0.refreshed, [f.first])
        XCTAssertEqual(result.0.failed, [failed])
        XCTAssertEqual(result.0.skippedRunning, [f.running])
        XCTAssertEqual(result.1?.items.count, 1)
        let state = await p14.state()
        XCTAssertEqual(state.projections.values.first?.requests.map(\.kind), [.operationFailed])
        XCTAssertEqual(state.projections.values.first?.requests.first?.id.subjectID, .operation(failed.operation.operationID))
        XCTAssertEqual(state.projections.values.first?.requests.first?.routingIntent, NotificationRoutingIntent.none)
    }

    func testSuccessfulRefreshReplayAndReorderedSelectionUseOneIdentifier() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        let candidates: [(InstalledApplicationRevisionBinding, BackgroundEligibilityReason)] =
            [(f.first, .eligible), (f.second, .eligible)]
        let committed = try [f.work(f.first), f.work(f.second)]
        let first = try await f.deliver(p14, candidates: candidates, outcome: .newData(committed))
        let replay = try await f.deliver(p14, candidates: Array(candidates.reversed()), outcome: .newData(Array(committed.reversed())))
        XCTAssertEqual(first.0.refreshed, replay.0.refreshed)
        XCTAssertEqual(first.1?.items.map(\.notificationID), replay.1?.items.map(\.notificationID))
        let state = await p14.state()
        XCTAssertEqual(state.projections.count, 1)
        XCTAssertEqual(state.projections.values.first?.requests.map(\.kind), [.operationSucceeded])
    }

    func testSkippedOrUnknownWorkCannotBecomeSuccess() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        let skipped = try await f.deliver(p14, candidates: [(f.running, .alreadyRunning)], outcome: .noData)
        XCTAssertEqual(skipped.0.skippedRunning, [f.running])
        XCTAssertNil(skipped.1)
        let unknown = try f.failure(f.first, certainty: .unknown)
        let result = try await f.deliver(p14, candidates: [(f.first, .eligible)],
            outcome: .failed(unknown.failure, committed: []), failures: [unknown])
        XCTAssertEqual(result.0.failed, [unknown])
        XCTAssertTrue(result.0.refreshed.isEmpty)
        XCTAssertNil(result.1)
        let state = await p14.state()
        XCTAssertTrue(state.projections.isEmpty)
    }

    func testDetachedAndDuplicatedApplicationEvidenceIsRejected() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        let failed = try f.failure(f.first)
        await expect(.staleGeneration) {
            _ = try await f.deliver(p14, candidates: [(f.first, .eligible), (f.running, .alreadyRunning)],
                outcome: .newData([f.work(f.running)]))
        }
        await expect(.invalidInput) {
            _ = try await f.deliver(p14, candidates: [(f.first, .eligible)],
                outcome: .failed(f.groupFailure, committed: [f.work(f.first)]), failures: [failed])
        }
        let state = await p14.state()
        XCTAssertEqual(state.reads, 0)
        XCTAssertTrue(state.projections.isEmpty)
    }

    func testFreshDeniedPermissionAndStalePostReadContextNeverSchedule() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        await p14.deny()
        let denied = try await f.deliver(p14, candidates: [(f.first, .eligible)], outcome: .newData([f.work(f.first)]))
        XCTAssertNil(denied.1)
        let foreign = try NotificationContext(scope: f.context.scope, generations: f.context.generations,
            notificationGeneration: .init(rawValue: 2))
        await expect(.staleGeneration) {
            _ = try await f.deliver(p14, candidates: [(f.first, .eligible)], outcome: .newData([f.work(f.first)]),
                current: { expected in
                    let state = await p14.state()
                    return state.reads < 2 ? expected : foreign
                })
        }
        let state = await p14.state()
        XCTAssertEqual(state.reads, 2)
        XCTAssertTrue(state.projections.isEmpty)
    }

    func testTipFiresAfterThreeHoursAndP14ReplaySurvivesReopening() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        let initialStore = try await f.storage.open()
        let initialRepo = try f.repository(initialStore)
        let result = try await f.tip(p14, commit: { try await f.reserve($0, repo: initialRepo, store: initialStore) })
        XCTAssertEqual(result?.items.count, 1)
        let key = RequestID(f.storage.installation.rawValue)
        let original = try await initialRepo.retained(key, context: f.context, deadline: f.storage.deadline)
        let request = try XCTUnwrap(original?.requests.first)
        XCTAssertEqual(request.copy, .backgroundRefreshTip)
        XCTAssertEqual(request.routingIntent, .notificationSettings)
        XCTAssertEqual(request.schedule.fireAt, f.wall.addingTimeInterval(10_800))
        XCTAssertEqual(request.id.subjectID, .device(f.device))
        try await initialStore.close()

        let reopened = try await f.storage.open()
        let repo = try f.repository(reopened)
        let recovered = try await repo.retained(key, context: f.context, deadline: f.storage.deadline)
        XCTAssertEqual(recovered?.requests, original?.requests)
        let nextTrigger = try f.makeTrigger()
        let duplicate = try await f.tip(p14, trigger: nextTrigger,
            commit: { try await f.reserve($0, repo: repo, store: reopened) })
        XCTAssertNil(duplicate)
        let state = await p14.state()
        XCTAssertEqual(state.submissions, 1)
        try await reopened.close()
    }

    func testTipRespectsDisabledSwitchStoredMarkerAndForegroundScope() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        let unexpected: RefreshResultNotifications.CommitNewTip = { _ in throw RefreshProbeError.unexpected }
        let disabled = try await f.tip(p14, enabled: false, commit: unexpected)
        let completed = try await f.tip(p14, remembered: true, commit: unexpected)
        let foreground = try await f.tip(p14, trigger: f.makeTrigger(source: .foreground), commit: unexpected)
        XCTAssertNil(disabled)
        XCTAssertNil(completed)
        XCTAssertNil(foreground)
        let state = await p14.state()
        XCTAssertEqual(state.reads, 0)
        XCTAssertTrue(state.projections.isEmpty)
    }

    func testLostTipCommitDoesNotSubmitAndDiagnosticsAreRedacted() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        let failure = await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await f.tip(p14, commit: { _ in throw RefreshProbeError.lost("PRIVATE_NOTIFICATION_STORE") })
        }
        for text in [String(describing: failure), String(reflecting: failure), String(reflecting: try f.failure(f.first))] {
            XCTAssertFalse(text.contains("PRIVATE_NOTIFICATION_STORE"))
            XCTAssertFalse(text.contains(f.device.rawValue.uuidString))
            XCTAssertFalse(text.contains(f.first.key.effectiveBundleID.rawValue))
        }
        let state = await p14.state()
        XCTAssertEqual(state.submissions, 0)
    }

    func testDeadlineAndCancellationBeforePermissionDoNotSubmit() async throws {
        let f = try RefreshNotificationFixture()
        defer { f.storage.cleanup() }
        let p14 = RefreshNotificationProbe()
        await expect(.deadlineExceeded) {
            _ = try await f.deliver(p14, candidates: [(f.first, .eligible)], outcome: .newData([f.work(f.first)]),
                deadline: .init(instant: f.storage.clock.now()))
        }
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                try await f.deliver(p14, candidates: [(f.first, .eligible)], outcome: .newData([f.work(f.first)]),
                    current: {
                        withUnsafeCurrentTask { $0?.cancel() }
                        return $0
                    })
            }.value
        }
        let state = await p14.state()
        XCTAssertEqual(state.reads, 0)
        XCTAssertEqual(state.submissions, 0)
    }

    @discardableResult
    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable,
                        file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async -> Failure? {
        do {
            try await body()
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

private struct RefreshNotificationFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let context: NotificationContext
    let trigger: BackgroundTrigger
    let device = DeviceID(UUID())
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let first: InstalledApplicationRevisionBinding
    let second: InstalledApplicationRevisionBinding
    let running: InstalledApplicationRevisionBinding
    let firstOperation: OperationIdentity
    let secondOperation: OperationIdentity
    let runningOperation: OperationIdentity

    init() throws {
        storage = try ArtifactRepositoryFixture()
        context = try .init(scope: .init(installationID: storage.installation, deviceID: device),
            generations: .init(device: .init(rawValue: 1)), notificationGeneration: .init(rawValue: 1))
        trigger = try .init(id: .init(UUID()), source: .fetch, scope: context.scope, generations: context.generations,
            deadline: storage.deadline, completionToken: .init(id: UUID()))
        first = try Self.binding(device, name: "example.private-first")
        second = try Self.binding(device, name: "example.private-second")
        running = try Self.binding(device, name: "example.private-running")
        firstOperation = storage.newOperation()
        secondOperation = storage.newOperation()
        runningOperation = storage.newOperation()
    }

    private static func binding(_ device: DeviceID, name: String) throws -> InstalledApplicationRevisionBinding {
        try .init(installedApplicationID: .init(UUID()), key: .init(deviceID: device, effectiveBundleID: .init(name)),
            revision: .init(rawValue: 1))
    }

    private func operation(_ app: InstalledApplicationRevisionBinding) -> OperationIdentity {
        if app == first { return firstOperation }
        if app == second { return secondOperation }
        return runningOperation
    }

    private func scope(_ app: InstalledApplicationRevisionBinding) throws -> Scope {
        try .init(installationID: storage.installation, deviceID: device, appID: .installed(app.key))
    }

    var groupFailure: Failure {
        Failure(classification: .init(domain: .application, code: .partialEffect, phase: .observing,
            retry: .afterReconciliation, effectCertainty: .partial, recoveryAction: .reconcileEffect), scope: context.scope)
    }

    func failure(_ app: InstalledApplicationRevisionBinding, certainty: EffectCertainty = .unavailable) throws
        -> RefreshResultNotifications.AppFailure {
        let operation = operation(app)
        return .init(application: app, operation: operation, failure:
            Failure(classification: .init(domain: .application, code: .backendFailure, phase: .observing,
                retry: .never, effectCertainty: certainty, recoveryAction: .none), operationID: operation.operationID,
                attemptID: operation.attemptID, scope: try scope(app)))
    }

    func work(_ app: InstalledApplicationRevisionBinding) throws -> BackgroundCommittedWork {
        let operation = operation(app)
        let digest = try SHA256Digest(bytes: Data(repeating: 47, count: 32))
        return try .init(triggerID: trigger.id, identity: operation, kind: .profileRefresh, scope: scope(app),
            generations: context.generations,
            receipt: .init(operationID: operation.operationID, attemptID: operation.attemptID,
                planVersion: .init(revision: 1, digest: digest), observedEffectIDs: [.init(UUID())],
                outcomeDigest: digest, committedAt: wall))
    }

    func makeTrigger(source: BackgroundTriggerSource = .fetch) throws -> BackgroundTrigger {
        try .init(id: .init(UUID()), source: source, scope: context.scope, generations: context.generations,
            deadline: storage.deadline, completionToken: source == .foreground ? nil : .init(id: UUID()))
    }

    func deliver(_ probe: RefreshNotificationProbe,
                 candidates: [(InstalledApplicationRevisionBinding, BackgroundEligibilityReason)],
                 outcome: TriggerCompletionOutcome, failures: [RefreshResultNotifications.AppFailure] = [],
                 suppression: RefreshResultNotifications.Suppression? = nil, deadline: MonotonicDeadline? = nil,
                 current: @escaping RefreshResultNotifications.ReadCurrent = { $0 }) async throws
        -> (RefreshResultNotifications.Report, NotificationScheduleReceipt?) {
        let selection = try BackgroundRefreshSelection(scope: context.scope, generations: context.generations,
            interactionPolicy: .backgroundReadOnly, deadline: storage.deadline, candidates: candidates.map {
                .init(application: $0.0, reason: $0.1, lastRefreshAgeNanoseconds: nil, expiresAt: nil)
            })
        let completion = try TriggerCompletion(trigger: trigger, completedAt: storage.clock.now(), outcome: outcome)
        let flow = RefreshResultNotifications(notifications: probe, clock: storage.clock, wallClock: { wall },
            readCurrent: current)
        return try await flow.deliverResult(trigger: trigger, selection: selection, completion: completion,
            failures: failures, suppression: suppression, context: context, revision: .init(rawValue: 1),
            schedule: .init(fireAt: wall, expiresAt: wall.addingTimeInterval(60)), deadline: deadline ?? storage.deadline)
    }

    func tip(_ probe: RefreshNotificationProbe, enabled: Bool = true, remembered: Bool = false,
             trigger: BackgroundTrigger? = nil, commit: RefreshResultNotifications.CommitNewTip) async throws
        -> NotificationScheduleReceipt? {
        let id = try SettingID(M14Settings.backgroundRefreshEnabledSettingID)
        let snapshot = try ConfigSnapshot(id: .init(scope: storage.scope, schemaVersion: M14Settings.configurationSchemaVersion,
            revision: .init(rawValue: 1)), scope: storage.settings, settings: [.init(identity: .init(id: id, scope: storage.settings),
                value: .init(boolean: enabled), businessOwner: .background)])
        let configuration = try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: storage.settings)
        let marker = remembered ? try M15LaunchReminderState(scope: storage.scope, ownerRevision: .init(rawValue: 1),
            presentedLaunchReminderNotification: true) : nil
        let reminder = try M15LaunchReminderProjection(state: marker, expectedScope: storage.scope, schema: storage.schema,
            storeRevision: .init(schemaID: storage.schema.id, schemaVersion: storage.schema.version, scope: storage.scope,
                generations: storage.generations, value: remembered ? 1 : 0))
        let flow = RefreshResultNotifications(notifications: probe, clock: storage.clock, wallClock: { wall },
            readCurrent: { $0 })
        return try await flow.scheduleFirstFetchTip(trigger: trigger ?? self.trigger, configuration: configuration,
            reminder: reminder, context: context, deadline: storage.deadline, commit: commit)
    }

    func repository(_ store: PrivateStore) throws -> NotificationsRepository {
        try .init(store: store, schema: storage.schema, installationID: storage.installation,
            discovery: ResourceRecoveryStore(store: store, schema: storage.schema, clock: storage.clock),
            clock: storage.clock, wallClock: { wall }, current: { $0 })
    }

    func reserve(_ projection: NotificationProjection, repo: NotificationsRepository, store: PrivateStore) async throws -> Bool {
        let expected = try await store.revision(for: context.scope, generations: context.generations)
        guard try await repo.retained(projection.idempotencyKey, context: context, deadline: storage.deadline) == nil else {
            return false
        }
        let receipt = try await repo.write(projection, replacing: nil, expected: expected,
            operation: storage.newOperation(), batchID: UUID())
        if case .unknown(let failure) = receipt.disposition { throw failure }
        guard receipt.certainty == .confirmed else { throw RefreshProbeError.unexpected }
        return true
    }
}

private enum RefreshProbeError: Error {
    case lost(String)
    case unexpected
}

private actor RefreshNotificationProbe: NotificationsPort {
    private var projections: [RequestID: NotificationProjection] = [:]
    private var reads = 0
    private var submissions = 0
    private var denied = false

    func deny() { denied = true }
    func state() -> (projections: [RequestID: NotificationProjection], reads: Int, submissions: Int) {
        (projections, reads, submissions)
    }

    func authorization(_ request: AuthorizationRequest) throws -> AuthorizationObservation {
        guard request.mode == .observeCurrent, request.interactionPolicy == .backgroundReadOnly else {
            throw RefreshProbeError.unexpected
        }
        reads += 1
        return try .init(requestID: request.requestID, context: request.context, status: denied ? .denied : .authorized,
            permissions: denied ? [] : [.alert], observedAt: ArtifactRepositoryClock().now(),
            evidence: .init(level: .independentlyObserved))
    }

    func reconcile(_ desired: NotificationProjection) throws -> NotificationScheduleReceipt {
        submissions += 1
        projections[desired.idempotencyKey] = desired
        return try .init(context: desired.context, requestID: desired.idempotencyKey,
            expectedNotificationIDs: Set(desired.requests.map(\.id)), items: desired.requests.map {
                try .init(notificationID: $0.id, idempotencyKey: $0.idempotencyKey,
                    outcome: .scheduled(.init(level: .serviceAcknowledged)))
            })
    }

    func apply(_ event: NotificationEvent) throws -> NotificationScheduleReceipt { throw RefreshProbeError.unexpected }
    func cancel(_ ids: Set<NotificationID>) throws { throw RefreshProbeError.unexpected }
}
