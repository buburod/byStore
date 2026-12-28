import ByStoreDomain
@_spi(NotificationSystem) import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTNTF0004Tests: XCTestCase {
    func testReadOnlyBackgroundAndForegroundNeverPrompt() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe(state: .init(status: .notDetermined, permissions: []))
        let coordinator = f.coordinator(system)
        for policy in [InteractionPolicy.backgroundReadOnly, .foreground] {
            let request = try f.query(policy: policy)
            let current = try await coordinator.authorization(request)
            XCTAssertEqual(current.status, .notDetermined)
            XCTAssertEqual(current.requestID, request.requestID)
            XCTAssertFalse(current.canScheduleAlerts)
        }
        let counts = await system.counts()
        XCTAssertEqual(counts.reads, 2)
        XCTAssertEqual(counts.prompts, 0)
        XCTAssertEqual(counts.consumed, 0)
    }

    func testPromptReadsOSDenialAndDoesNotReuseForegroundAction() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe(state: .init(status: .notDetermined, permissions: []),
            response: .init(status: .denied, permissions: []))
        let coordinator = f.coordinator(system)
        let request = try f.prompt()
        let denied = try await coordinator.authorization(request)
        XCTAssertEqual(denied.status, .denied)
        XCTAssertEqual(denied.permissions, [])
        XCTAssertFalse(denied.canScheduleAlerts)
        await expect(.userRejected, .unavailable) {
            _ = try await coordinator.authorization(request)
        }
        let counts = await system.counts()
        XCTAssertEqual(counts.prompts, 1)
        XCTAssertEqual(counts.reads, 1)
        XCTAssertEqual(counts.consumed, 1)
    }

    func testProvisionalAndEphemeralAreIndependentFromLaterRevocation() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe(state: .init(status: .provisional, permissions: [.alert]))
        let coordinator = f.coordinator(system)
        let first = try await coordinator.authorization(f.query())
        XCTAssertEqual(first.status, .provisional)
        XCTAssertTrue(first.canScheduleAlerts)

        await system.set(.init(status: .ephemeral, permissions: [.badge]))
        let temporary = try await coordinator.authorization(f.query())
        XCTAssertEqual(temporary.status, .ephemeral)
        XCTAssertEqual(temporary.permissions, [.badge])
        XCTAssertFalse(temporary.canScheduleAlerts)

        await system.set(.init(status: .denied, permissions: []))
        let revoked = try await coordinator.authorization(f.query())
        XCTAssertEqual(revoked.status, .denied)
        XCTAssertFalse(revoked.canScheduleAlerts)
        let counts = await system.counts()
        XCTAssertEqual(counts.prompts, 0)
    }

    func testWrongForegroundActionOrLostSceneCannotEnterSystemPrompt() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe()
        let coordinator = f.coordinator(system)
        await expect(.userRejected, .unavailable) {
            _ = try await coordinator.authorization(f.prompt(action: .init(UUID())))
        }
        let displaced = f.coordinator(system, current: { context in
            let counts = await system.counts()
            return .init(context: context, foreground: counts.consumed == 0)
        })
        await expect(.userRejected, .unavailable) {
            _ = try await displaced.authorization(f.prompt())
        }
        let counts = await system.counts()
        XCTAssertEqual(counts.consumed, 1)
        XCTAssertEqual(counts.prompts, 0)
        XCTAssertEqual(counts.reads, 0)
    }

    func testConcurrentActionCannotDuplicateAnOutstandingPrompt() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe(response: .init(status: .authorized, permissions: [.alert, .sound]),
            holdPrompt: true)
        let coordinator = f.coordinator(system)
        let request = try f.prompt()
        let first = Task {
            do {
                let observation = try await coordinator.authorization(request)
                await system.finished()
                return observation
            } catch {
                await system.finished()
                throw error
            }
        }
        guard await system.promptDidStart() else {
            _ = try await first.value
            return XCTFail("Expected system prompt to start")
        }
        await expect(.unavailable, .unavailable) {
            _ = try await coordinator.authorization(request)
        }
        await system.continuePrompt()
        let result = try await first.value
        XCTAssertEqual(result.status, .authorized)
        XCTAssertEqual(result.permissions, [.alert, .sound])
        XCTAssertTrue(result.canScheduleAlerts)
        let counts = await system.counts()
        XCTAssertEqual(counts.prompts, 1)
        XCTAssertEqual(counts.reads, 1)
    }

    func testForeignScopeAndOldPermissionObservationAreRejected() async throws {
        let f = try PermissionFixture()
        let other = try PermissionFixture()
        let system = PermissionProbe()
        let displaced = f.coordinator(system, current: { _ in .init(context: other.context, foreground: true) })
        await expect(.staleGeneration, .unavailable) {
            _ = try await displaced.authorization(f.query())
        }
        let old = NotificationAuthorization(clock: PermissionClock(), readCurrent: { .init(context: $0, foreground: true) },
            consumeForegroundAction: { _, _ in false }, observe: { request in
                try .init(requestID: request.requestID, context: request.context, status: .authorized,
                    permissions: [.alert], observedAt: .init(uptimeNanoseconds: 9),
                    evidence: .init(level: .independentlyObserved))
            }, prompt: { try await system.unexpectedPrompt($0) })
        await expect(.staleGeneration, .unavailable) {
            _ = try await old.authorization(f.query())
        }
        let counts = await system.counts()
        XCTAssertEqual(counts.prompts, 0)
        XCTAssertEqual(counts.reads, 0)
    }

    func testDeadlineAndCancellationBeforeThePromptHaveNoEffect() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe()
        let coordinator = f.coordinator(system)
        await expect(.deadlineExceeded, .unavailable) {
            _ = try await coordinator.authorization(f.query(deadline: .init(instant: PermissionClock().now())))
        }
        let cancelling = f.coordinator(system, current: { context in
            withUnsafeCurrentTask { $0?.cancel() }
            return .init(context: context, foreground: true)
        })
        let task = Task { try await cancelling.authorization(f.prompt()) }
        await expect(.cancelled, .cancelled) { _ = try await task.value }
        let counts = await system.counts()
        XCTAssertEqual(counts.prompts, 0)
        XCTAssertEqual(counts.reads, 0)
        XCTAssertEqual(counts.consumed, 0)
    }

    func testPromptFailureRemainsUnknownUntilAnIndependentRead() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe(state: .init(status: .notDetermined, permissions: []),
            response: .init(status: .authorized, permissions: [.alert]), losePromptResult: true)
        let coordinator = f.coordinator(system)
        await expect(.unknownOutcome, .unknown) {
            _ = try await coordinator.authorization(f.prompt())
        }
        let current = try await coordinator.authorization(f.query())
        XCTAssertTrue(current.canScheduleAlerts)
        let counts = await system.counts()
        XCTAssertEqual(counts.prompts, 1)
        XCTAssertEqual(counts.reads, 1)
        XCTAssertEqual(counts.consumed, 1)
    }

    func testPlatformBoundaryRejectsDirectPromptThroughAnObservationRequest() async throws {
        let f = try PermissionFixture()
        let system = PermissionProbe()
        await expect(.userRejected, .unavailable) {
            _ = try await f.client(system).requestAfterForegroundAction(f.query())
        }
        let counts = await system.counts()
        XCTAssertEqual(counts.prompts, 0)
    }

    func testNativeReadOnlyAdapterBindsItsObservationToTheExactRequest() async throws {
        let f = try PermissionFixture()
        let request = try f.query()
        #if os(iOS)
        let client = UserNotificationClient(clock: PermissionClock())
        #else
        let client = f.client(PermissionProbe(state: .init(status: .authorized, permissions: [.alert])))
        #endif
        let result = try await client.observe(request)
        XCTAssertEqual(result.requestID, request.requestID)
        XCTAssertEqual(result.context, request.context)
        XCTAssertEqual(result.evidence.level, .independentlyObserved)
        XCTAssertFalse(String(reflecting: result).contains(f.context.scope.installationID.rawValue.uuidString))
    }

    func testAdapterErrorsAreTypedAndRedactedAtThePublicBoundary() async throws {
        let f = try PermissionFixture()
        let failed = UserNotificationClient(clock: PermissionClock(), settings: {
            throw NSError(domain: "PRIVATE-NOTIFICATION-OS-DETAIL", code: 404)
        }, ask: {
            throw NSError(domain: "PRIVATE-NOTIFICATION-OS-DETAIL", code: 405)
        })
        await expect(.unavailable, .unavailable) {
            _ = try await failed.observe(f.query())
        }
        await expect(.unknownOutcome, .unknown) {
            _ = try await failed.requestAfterForegroundAction(f.prompt())
        }
    }

    private func expect(_ code: FailureCode, _ certainty: EffectCertainty, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed authorization failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertEqual((error as? Failure)?.effectCertainty, certainty, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("PRIVATE-NOTIFICATION-OS-DETAIL"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE-NOTIFICATION-OS-DETAIL"), file: file, line: line)
        }
    }
}

private struct PermissionFixture: Sendable {
    let context: NotificationContext
    let action = RequestID(UUID())
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 60))

    init() throws {
        context = try .init(scope: Scope(installationID: .init(UUID())), generations: .init(),
            notificationGeneration: .init(rawValue: 1))
    }

    func query(policy: InteractionPolicy = .backgroundReadOnly, deadline: MonotonicDeadline? = nil)
        throws -> AuthorizationRequest {
        try .init(requestID: .init(UUID()), context: context, deadline: deadline ?? self.deadline,
            mode: .observeCurrent, interactionPolicy: policy)
    }

    func prompt(action: RequestID? = nil) throws -> AuthorizationRequest {
        try .init(requestID: .init(UUID()), context: context, deadline: deadline,
            mode: .requestAfterUserAction(action ?? self.action), interactionPolicy: .foreground)
    }

    func client(_ system: PermissionProbe) -> UserNotificationClient {
        .init(clock: PermissionClock(), settings: { await system.settings() }, ask: { try await system.ask() })
    }

    func coordinator(_ system: PermissionProbe, current: NotificationAuthorization.ReadCurrent? = nil)
        -> NotificationAuthorization {
        let client = client(system)
        return .init(clock: PermissionClock(), readCurrent: current ?? { .init(context: $0, foreground: true) },
            consumeForegroundAction: { action, request in
                guard action == self.action, request.context == context else { return false }
                return await system.consume(action)
            }, observe: { try await client.observe($0) }, prompt: { try await client.requestAfterForegroundAction($0) })
    }
}

private struct PermissionClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private actor PermissionProbe {
    struct Counts: Sendable {
        let reads: Int
        let prompts: Int
        let consumed: Int
    }

    private var state: UserNotificationClient.Settings
    private let response: UserNotificationClient.Settings?
    private let holdPrompt: Bool
    private let losePromptResult: Bool
    private var consumed = Set<RequestID>()
    private var reads = 0
    private var prompts = 0
    private var didFinish = false
    private var entry: CheckedContinuation<Bool, Never>?
    private var hold: CheckedContinuation<Void, Never>?

    init(state: UserNotificationClient.Settings = .init(status: .notDetermined, permissions: []),
         response: UserNotificationClient.Settings? = nil, holdPrompt: Bool = false, losePromptResult: Bool = false) {
        self.state = state
        self.response = response
        self.holdPrompt = holdPrompt
        self.losePromptResult = losePromptResult
    }

    func set(_ state: UserNotificationClient.Settings) { self.state = state }
    func consume(_ action: RequestID) -> Bool { consumed.insert(action).inserted }
    func counts() -> Counts { Counts(reads: reads, prompts: prompts, consumed: consumed.count) }

    func settings() -> UserNotificationClient.Settings {
        reads += 1
        return state
    }

    func ask() async throws {
        prompts += 1
        if holdPrompt {
            await withCheckedContinuation { continuation in
                hold = continuation
                entry?.resume(returning: true)
                entry = nil
            }
        }
        if let response { state = response }
        if losePromptResult { throw NSError(domain: "PRIVATE-NOTIFICATION-OS-DETAIL", code: 401) }
    }

    func unexpectedPrompt(_ request: AuthorizationRequest) throws -> AuthorizationObservation {
        throw CocoaError(.featureUnsupported)
    }

    func promptDidStart() async -> Bool {
        if hold != nil { return true }
        if didFinish { return false }
        return await withCheckedContinuation { entry = $0 }
    }

    func continuePrompt() {
        hold?.resume()
        hold = nil
    }

    func finished() {
        didFinish = true
        entry?.resume(returning: false)
        entry = nil
    }
}
