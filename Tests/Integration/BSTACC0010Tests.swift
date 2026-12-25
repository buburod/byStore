import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTACC0010Tests: XCTestCase {
    func testSavedEditAndReopenPreserveTheOriginalLoginHeaders() async throws {
        let fixture = try HeaderCustomizationFixture()
        let first = fixture.stack
        let initial = try await first.service.snapshot(fixture.settingScope)
        let original = try fixture.login(attempt: 1)
        let frozen = try await first.workflow.freeze(for: original, activeRevision: initial.revision)
        let originalValues = try await first.workflow.values(from: frozen, for: original)
        XCTAssertEqual(frozen.operation, original.operation)
        XCTAssertEqual(frozen.scope, original.scope)
        XCTAssertEqual(frozen.revision, initial.revision)

        let editor = try await fixture.editor(first, base: initial)
        let candidate = try await editor.importRawJSON(fixture.validJSON)
        XCTAssertEqual(candidate.changePlan.validation.affectedOwners, [.accounts])
        XCTAssertEqual(candidate.changePlan.validation.effects, [.invalidateGeneration])
        XCTAssertEqual(candidate.changePlan.validation.transitions, [.drain])
        XCTAssertEqual(candidate.changePlan.validation.effectiveChangeIDs.count, 10)
        let afterPreview = try await first.service.snapshot(fixture.settingScope)
        XCTAssertEqual(afterPreview.id, initial.id)

        let result = try await editor.save(authorizedPlan: fixture.authorize(candidate.changePlan))
        XCTAssertEqual(result.savedSnapshot.revision, try initial.revision.successor())
        XCTAssertEqual(result.status, .effectsPending)
        XCTAssertNil(result.activeRevision)
        let effects = await first.owner.steps
        XCTAssertEqual(effects, [.drain, .apply])

        let duringLogin = try await first.workflow.values(from: frozen, for: original)
        XCTAssertEqual(duringLogin, originalValues)
        let waiting = try fixture.login(attempt: 2)
        await expect(.staleGeneration) {
            try await first.workflow.freeze(for: waiting, activeRevision: initial.revision)
        }
        try await first.store.close()

        let reopened = try fixture.openStack()
        let saved = try await reopened.service.snapshot(fixture.settingScope)
        XCTAssertEqual(saved.id, result.savedSnapshot.id)
        // Model the owner supplying the revision it adopted for a new attempt.
        let later = try await reopened.workflow.freeze(for: waiting, activeRevision: saved.revision)
        let current = try await reopened.workflow.values(from: later, for: waiting)
        XCTAssertEqual([
            current.grandSlamService.rawValue, current.grandSlamHeaderVersion.rawValue,
            current.grandSlamAuthApp.rawValue, current.grandSlamUserAgent.rawValue,
            current.appleAuthAppIDKey.rawValue, current.appleAuthUserAgent.rawValue,
            current.developerServicesClientID.rawValue, current.developerServicesProtocolVersion.rawValue,
            current.developerServicesServicesProtocolVersion.rawValue, current.developerServicesUserAgent.rawValue,
        ], fixture.expectedValues)
        let originalAfterReopen = try await reopened.workflow.values(from: frozen, for: original)
        XCTAssertEqual(originalAfterReopen, originalValues)
        XCTAssertNotEqual(current, originalAfterReopen)
        assertRedacted(frozen, missing: [fixture.accountID.rawValue.uuidString, original.password.id.uuidString])
        assertRedacted(current, missing: fixture.expectedValues)
        try await reopened.store.close()
    }

    func testMalformedAndReservedJSONCannotAlterLastGoodOrDispatchOwnerEffects() async throws {
        let fixture = try HeaderCustomizationFixture()
        let stack = fixture.stack
        let initial = try await stack.service.snapshot(fixture.settingScope)
        let editor = try await fixture.editor(stack, base: initial)
        let lastGood = try await editor.importRawJSON(fixture.validJSON)
        let validText = try XCTUnwrap(String(data: fixture.validJSON, encoding: .utf8))
        let privateSentinel = "private-rejected-header-value"
        let invalid = [
            Data("{\"Authorization\":\"\(privateSentinel)\"".utf8),
            Data(validText.replacingOccurrences(of: "{\"appleAuth\"", with: "{\"Authorization\":\"\(privateSentinel)\",\"appleAuth\"").utf8),
            Data(validText.replacingOccurrences(of: "\"clientID\":", with: "\"Cookie\":\"\(privateSentinel)\",\"clientID\":").utf8),
            Data(validText.replacingOccurrences(of: "\"clientID\":", with: "\"clientID\":\"duplicate\",\"clientID\":").utf8),
            Data(validText.replacingOccurrences(of: "\"fixture-service\"", with: "\"\(privateSentinel)\\r\\n\"").utf8),
            Data(validText.replacingOccurrences(of: "\"fixture-service\"", with: "false").utf8),
            Data(validText.replacingOccurrences(of: fixture.expectedValues[4], with: "invalid-hex").utf8),
            Data([0xff, 0x7b, 0x7d]),
        ]
        XCTAssertTrue(invalid.allSatisfy { $0 != fixture.validJSON })
        for data in invalid {
            await expect(.invalidInput, missing: [privateSentinel, fixture.accountID.rawValue.uuidString]) {
                try await editor.importRawJSON(data)
            }
            let afterwards = await editor.state()
            XCTAssertEqual(afterwards.candidate, lastGood.candidate)
            XCTAssertEqual(afterwards.changePlan.id, lastGood.changePlan.id)
        }
        let after = try await stack.service.snapshot(fixture.settingScope)
        let steps = await stack.owner.steps
        XCTAssertEqual(after.id, initial.id)
        XCTAssertTrue(steps.isEmpty)
        try await stack.store.close()
    }

    func testFrozenHeadersRejectOtherAttemptsScopesAndGenerations() async throws {
        let fixture = try HeaderCustomizationFixture()
        let stack = fixture.stack
        let original = try fixture.login(attempt: 1)
        let snapshot = try await stack.service.snapshot(fixture.settingScope)
        let frozen = try await stack.workflow.freeze(for: original, activeRevision: snapshot.revision)
        let nextAttempt = try fixture.login(attempt: 2)
        let otherAccount = try fixture.login(attempt: 1, account: AccountID(rawValue: UUID()))
        let extended = try fixture.login(attempt: 1, deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 2000)))
        for request in [nextAttempt, otherAccount, extended] {
            await expect(.staleGeneration) { try await stack.workflow.values(from: frozen, for: request) }
        }
        let replacement = ContextGenerations(account: AccountGeneration(rawValue: 2), session: SessionGeneration(rawValue: 1))
        try await stack.fence.replace(replacement, for: original.scope.scope)
        await expect(.staleGeneration) { try await stack.workflow.values(from: frozen, for: original) }
        try await stack.store.close()
    }

    func testGenerationChangeWhileTheSnapshotIsReadRejectsTheProjection() async throws {
        let fixture = try HeaderCustomizationFixture()
        let stack = fixture.stack
        let original = try fixture.login(attempt: 1)
        let base = try await stack.service.snapshot(fixture.settingScope)
        let gate = HeaderReadGate()
        let workflow = AppleClientHeaderCustomization(
            configuration: HeaderSnapshotReader { scope in
                let snapshot = try await stack.service.snapshot(scope)
                await gate.pause()
                return snapshot
            }, generations: stack.fence, clock: fixture.clock
        )
        let attempt = Task { try await workflow.freeze(for: original, activeRevision: base.revision) }
        await gate.wait()
        try await stack.fence.replace(ContextGenerations(account: AccountGeneration(rawValue: 2)), for: original.scope.scope)
        await gate.resume()
        await expect(.staleGeneration) { try await attempt.value }
        try await stack.store.close()
    }

    func testCancellationAfterReadDiscardsTheFrozenValue() async throws {
        let fixture = try HeaderCustomizationFixture()
        let stack = fixture.stack
        let login = try fixture.login(attempt: 1)
        let base = try await stack.service.snapshot(fixture.settingScope)
        let gate = HeaderReadGate()
        let workflow = AppleClientHeaderCustomization(
            configuration: HeaderSnapshotReader { scope in
                let snapshot = try await stack.service.snapshot(scope)
                await gate.pause()
                return snapshot
            }, generations: stack.fence, clock: fixture.clock
        )
        let attempt = Task { try await workflow.freeze(for: login, activeRevision: base.revision) }
        await gate.wait()
        attempt.cancel()
        await gate.resume()
        await expect(.cancelled) { try await attempt.value }
        let after = try await stack.service.snapshot(fixture.settingScope)
        XCTAssertEqual(after.id, base.id)
        try await stack.store.close()
    }

    func testExpiredAndCancelledAdmissionBeforeReadAndTypedStoreFailure() async throws {
        let fixture = try HeaderCustomizationFixture()
        let login = try fixture.login(attempt: 1)
        let expired = try fixture.login(attempt: 2, deadline: MonotonicDeadline(instant: fixture.clock.now()))
        let recorder = HeaderReadGate()
        let privateSentinel = "private-synthetic-storage-message"
        let unavailable = AppleClientHeaderCustomization(
            configuration: HeaderSnapshotReader { _ in
                await recorder.recordRead()
                throw HeaderFixtureError.storage(privateSentinel)
            }, generations: fixture.stack.fence, clock: fixture.clock
        )
        let revision = ConfigurationRevision(rawValue: 0)
        await expect(.deadlineExceeded) { try await unavailable.freeze(for: expired, activeRevision: revision) }
        let suspendUntilCancelled = HeaderReadGate()
        let cancelled = Task {
            await suspendUntilCancelled.pause()
            return try await unavailable.freeze(for: login, activeRevision: revision)
        }
        await suspendUntilCancelled.wait()
        cancelled.cancel()
        await suspendUntilCancelled.resume()
        await expect(.cancelled) { try await cancelled.value }
        let before = await recorder.readCount
        XCTAssertEqual(before, 0)
        await expect(.unavailable, missing: [privateSentinel, fixture.accountID.rawValue.uuidString]) {
            try await unavailable.freeze(for: login, activeRevision: revision)
        }
        let after = await recorder.readCount
        XCTAssertEqual(after, 1)
        try await fixture.stack.store.close()
    }

    private func expect<T>(
        _ code: FailureCode, missing: [String] = [], file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> T
    ) async {
        do {
            _ = try await body()
            XCTFail("Expected a typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            assertRedacted(error, missing: missing, file: file, line: line)
        }
    }

    private func assertRedacted(
        _ value: Any, missing: [String], file: StaticString = #filePath, line: UInt = #line
    ) {
        for text in [String(describing: value), String(reflecting: value)] {
            for sentinel in missing {
                XCTAssertFalse(text.contains(sentinel), file: file, line: line)
            }
        }
    }
}

private final class HeaderCustomizationFixture {
    let root: URL
    let installationID = InstallationID(rawValue: UUID())
    let accountID = AccountID(rawValue: UUID())
    let clock = HeaderFixtureClock()
    let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), session: SessionGeneration(rawValue: 1))
    let schema: StoreSchema
    let settingSchema: SettingSchema
    let settingScope: SettingScope
    let validJSON: Data
    let expectedValues = [
        "fixture-service", "fixture-version", "fixture-app", "fixture-grand-slam",
        String(repeating: "aB01", count: 16), "fixture-apple-auth",
        "fixture-client", "fixture-protocol", "fixture-services", "fixture-developer-services",
    ]
    let stack: Stack

    struct Stack: Sendable {
        let store: PrivateStore
        let service: ConfigurationService
        let fence: ConfigurationGenerationFenceCoordinator
        let owner: HeaderFixtureOwner
        let workflow: AppleClientHeaderCustomization
    }

    init() throws {
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
        settingSchema = try SettingSchema(registry: M03Settings.configurationRegistry())
        root = FileManager.default.temporaryDirectory.appendingPathComponent("header-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        settingScope = try SettingScope(installationID: installationID, accountID: accountID)
        let v = expectedValues
        validJSON = try JSONSerialization.data(withJSONObject: [
            "grandSlam": ["service": v[0], "headerVersion": v[1], "authApp": v[2], "userAgent": v[3]],
            "appleAuth": ["appIDKey": v[4], "userAgent": v[5]],
            "developerServices": ["clientID": v[6], "protocolVersion": v[7], "servicesProtocolVersion": v[8], "userAgent": v[9]],
        ], options: [.sortedKeys])
        stack = try Self.makeStack(root: root, schema: schema, settingSchema: settingSchema, scope: settingScope,
                                   generations: generations, clock: clock)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func openStack() throws -> Stack {
        try Self.makeStack(root: root, schema: schema, settingSchema: settingSchema, scope: settingScope,
                           generations: generations, clock: clock)
    }

    private static func makeStack(
        root: URL, schema: StoreSchema, settingSchema: SettingSchema, scope: SettingScope,
        generations: ContextGenerations, clock: HeaderFixtureClock
    ) throws -> Stack {
        let store = PrivateStore(rootURL: root, installationID: scope.identity.installationID, clock: clock, writerAuthorized: true)
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        let repository = ConfigurationRepository(
            store: store, schema: schema, settingSchema: settingSchema, currentGenerations: generations,
            clock: clock, generationFence: fence
        )
        let owner = HeaderFixtureOwner()
        let service = try ConfigurationService(
            repository: repository, schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(owner: .accounts, port: owner)]
        )
        return Stack(store: store, service: service, fence: fence, owner: owner,
                     workflow: AppleClientHeaderCustomization(configuration: service, generations: fence, clock: clock))
    }

    func editor(_ stack: Stack, base: ConfigSnapshot) async throws -> ConfigurationEditorSession {
        let context = try FrozenContext(operationID: OperationID(rawValue: UUID()), scope: settingScope.identity,
            configurationRevision: base.revision, generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)), interactionPolicy: .foreground)
        return try await ConfigurationEditorSession.open(editor: .sideSign, configuration: stack.service,
                                                         scope: settingScope, context: context)
    }

    func login(attempt: UInt8, account: AccountID? = nil, deadline: MonotonicDeadline? = nil) throws -> LoginInput {
        let scope = try AccountTeamScope(scope: Scope(installationID: installationID, accountID: account ?? accountID),
                                         generations: generations)
        let operation = OperationIdentity(operationID: OperationID(rawValue: rootOperationID),
            attemptID: AttemptID(rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, attempt))))
        let deadline = deadline ?? MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1000))
        let secret = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .accounts,
            purpose: .accountCredential, operation: operation, scope: scope.scope, generations: scope.generations,
            deadline: deadline)
        return LoginInput(operation: operation, scope: scope,
            emailLocator: try AccountEmailLocator(rawValue: "private-fixture@example.invalid"),
            password: secret, providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
                revision: ProviderConfigurationRevision(rawValue: 1)),
            deadline: deadline, interactionPolicy: .foreground)
    }

    private let rootOperationID = UUID()

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let context = plan.validation.context
        let attempt = AttemptID(rawValue: plan.id)
        let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: context.operationID,
            attemptID: attempt, generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1000)), choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                                    generations: request.generations, choice: .approve)
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan, request: request, answer: answer,
            validationContext: DecisionValidationContext(operationID: request.operationID, attemptID: attempt, generations: generations),
            at: clock.now(), expiresAt: Date(timeIntervalSinceNow: 30)
        )
        return try plan.authorizing(authorization, at: Date())
    }
}

private enum HeaderFixtureError: Error { case storage(String), unexpectedEffect }

private struct HeaderFixtureClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private actor HeaderFixtureOwner: ConfigurationOwnerTransitionPort {
    private(set) var steps: [ConfigurationOwnerTransitionStep] = []
    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { steps.append(.drain) }
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws { steps.append(.apply) }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { throw HeaderFixtureError.unexpectedEffect }
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        throw HeaderFixtureError.unexpectedEffect
    }
}

private struct HeaderSnapshotReader: ConfigurationPort {
    let read: @Sendable (SettingScope) async throws -> ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { try await read(scope) }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        throw HeaderFixtureError.unexpectedEffect
    }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw HeaderFixtureError.unexpectedEffect }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw HeaderFixtureError.unexpectedEffect
    }
}

private actor HeaderReadGate {
    private var arrived = false
    private var entered: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    private(set) var readCount = 0

    func recordRead() { readCount += 1 }
    func pause() async {
        arrived = true
        entered?.resume()
        entered = nil
        await withCheckedContinuation { release = $0 }
    }
    func wait() async {
        if !arrived { await withCheckedContinuation { entered = $0 } }
    }
    func resume() {
        release?.resume()
        release = nil
    }
}
