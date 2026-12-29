@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0003Tests: XCTestCase {
    func testStartupRotationUsesOneCASAndSurvivesReopen() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let flow = f.workflow(owner)
        let config = try f.configuration()
        let event = try f.append(code: 18)
        let first = try await flow.apply(event, configuration: config)
        let rotated = try await flow.apply(f.rotate(), configuration: config)
        let noChange = try await flow.apply(f.rotate(), configuration: config)
        XCTAssertEqual(first?.resultingRevision?.value, 1)
        XCTAssertEqual(rotated?.resultingRevision?.value, 2)
        XCTAssertNil(noChange)
        try await store.close()

        let reopened = try await f.open()
        let window = try await f.window(f.owner(reopened))
        let committed = try await f.storage.revision(reopened)
        XCTAssertEqual(window.current, [])
        XCTAssertEqual(window.previous, [try f.event(from: event)])
        XCTAssertEqual(committed.value, 2)
        XCTAssertEqual(f.console.values, ["operation 18"])
        try await reopened.close()
    }

    func testBoundedWindowReplacesOnlyThePreviousSegmentInOrder() throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let capacity = DiagnosticLogWindow.segmentCapacity
        let events = try (1...(2 * capacity + 1)).map { try f.event(from: f.append(code: UInt16($0))) }
        var window = try DiagnosticLogWindow()
        for event in events {
            window = try window.applying(.append(event))
        }
        XCTAssertEqual(window.current, [try XCTUnwrap(events.last)])
        XCTAssertEqual(window.previous, Array(events[capacity..<(2 * capacity)]))
        XCTAssertThrowsError(try DiagnosticLogWindow(current: events)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testConfiguredVerbosityAndStartupRotationAreIndependent() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let owner = try f.owner(await f.open())
        let flow = f.workflow(owner)
        let defaults = try f.configuration(["SET-071": true])
        let enabled = try f.configuration([
            "SET-036": false, "SET-053": true, "SET-054": true, "SET-055": true, "SET-056": true, "SET-146": true,
        ])
        let sources: [LoggingAndRotation.Source] = [.application, .operation(.installApp), .sideSign, .minimuxer]
        for source in sources {
            let suppressed = try await flow.apply(f.append(code: 1), configuration: defaults, source: source, verbose: true)
            XCTAssertNil(suppressed)
            let admitted = try await flow.apply(f.append(code: 2), configuration: enabled, source: source, verbose: true)
            XCTAssertEqual(admitted?.certainty, .confirmed)
        }
        let rotateDisabled = try await flow.apply(f.rotate(), configuration: enabled)
        XCTAssertNil(rotateDisabled)
        let window = try await f.window(owner)
        XCTAssertEqual(window.current.map(\.code.rawValue), [2, 2, 2, 2])
        XCTAssertTrue(window.previous.isEmpty)
        XCTAssertEqual(f.console.values, Array(repeating: "operation 2", count: 4))

        let masterOnly = try f.configuration(["SET-053": true])
        let stepOnly = try f.configuration(["SET-146": true])
        for configuration in [masterOnly, stepOnly] {
            let filtered = try await flow.apply(f.append(code: 3), configuration: configuration,
                source: .operation(.installApp), verbose: true)
            XCTAssertNil(filtered)
        }
    }

    func testNativeCallbackRedactsBeforeConsoleAndPersistentWindow() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let owner = try f.owner(await f.open())
        let flow = f.workflow(owner)
        let operation = f.storage.newOperation()
        let secret = "FixtureNativeHeaderSentinel"
        let event = try secret.withCString {
            try RedactedLogSink.nativeEvent(.failed, message: $0, operation: operation, at: f.wall)
        }
        let request = try f.request(.append(event), operation: operation)
        let config = try f.configuration(["SET-056": true, "SET-071": true])
        let committed = try await flow.apply(request, configuration: config, source: .minimuxer, verbose: true)
        XCTAssertEqual(committed?.certainty, .confirmed)
        XCTAssertEqual(f.console.values, ["operation 3"])
        let window = try await f.window(owner)
        XCTAssertEqual(window.current, [event])
        for output in [String(reflecting: request), String(reflecting: window), String(reflecting: event)] + f.console.values {
            XCTAssertFalse(output.contains(secret))
            XCTAssertFalse(output.contains(operation.operationID.rawValue.uuidString))
        }
    }

    func testUnknownBeforeSaveNeverEmitsOrReplacesLastGood() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let first = try await f.open()
        let original = try f.owner(first)
        let config = try f.configuration()
        _ = try await f.workflow(original).apply(f.append(code: 17), configuration: config)
        let lastGood = try await f.window(original)
        try await first.close()

        let uncertain = try await f.open(fault: .unknownBeforeSave)
        let owner = try f.owner(uncertain)
        let receipt = try await f.workflow(owner).apply(f.append(code: 33), configuration: config)
        XCTAssertEqual(receipt?.certainty, .unknown)
        XCTAssertNil(receipt?.resultingRevision)
        let after = try await f.window(owner)
        XCTAssertEqual(after, lastGood)
        XCTAssertEqual(f.console.values, ["operation 17"])
        try await uncertain.close()
    }

    func testLostSaveReplyIsReadBackWithoutASecondConsoleEvent() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open(fault: .unknownAfterSave)
        let owner = try f.owner(store)
        let flow = f.workflow(owner)
        let config = try f.configuration()
        let request = try f.append(code: 24)
        let receipt = try await flow.apply(request, configuration: config)
        XCTAssertEqual(receipt?.certainty, .confirmed)
        await expect(.staleGeneration) {
            _ = try await flow.apply(request, configuration: config)
        }
        let window = try await f.window(owner)
        XCTAssertEqual(window.current, [try f.event(from: request)])
        XCTAssertEqual(f.console.values, ["operation 24"])
    }

    func testStorageFailureDuringRotationPreservesTheCurrentSegment() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let first = try await f.open()
        let config = try f.configuration()
        let expected = try f.append(code: 4)
        _ = try await f.workflow(f.owner(first)).apply(expected, configuration: config)
        try await first.close()
        let failing = try await f.open(fault: .diskFullBeforeSave)
        let owner = try f.owner(failing)
        await expect(.persistenceFailure) {
            _ = try await f.workflow(owner).apply(f.rotate(), configuration: config)
        }
        let unchanged = try await f.window(owner)
        XCTAssertEqual(unchanged.current, [try f.event(from: expected)])
        XCTAssertTrue(unchanged.previous.isEmpty)
        XCTAssertEqual(f.console.values, ["operation 4"])
    }

    func testStaleConfigurationScopeGenerationAndCancellationDoNotLog() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let account = try Scope(installationID: f.storage.installation, accountID: .init(UUID()))
        let current = ContextGenerations(account: .init(rawValue: 4))
        let store = try await f.open()
        let owner = try f.owner(store, other: [account: current])
        let flow = f.workflow(owner)
        let config = try f.configuration()
        let staleContext = try f.makeContext(operation: f.storage.newOperation(), scope: account,
            generations: .init(account: .init(rawValue: 3)))
        await expect(.staleGeneration) {
            _ = try await flow.apply(f.rotate(context: staleContext), configuration: config)
        }
        let foreign = try Scope(installationID: .init(UUID()))
        let wrongScope = try f.makeContext(operation: f.storage.newOperation(), scope: foreign)
        await expect(.staleGeneration) {
            _ = try await flow.apply(f.rotate(context: wrongScope), configuration: config)
        }
        let newer = try f.configuration(revision: 9)
        await expect(.staleGeneration) {
            _ = try await flow.apply(f.append(code: 5), configuration: newer)
        }
        let request = try f.append(code: 5)
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await flow.apply(request, configuration: config)
            }.value
        }
        let expired = try f.request(request.change, operation: request.operation,
            deadline: .init(instant: f.storage.clock.now()))
        await expect(.deadlineExceeded) {
            _ = try await flow.apply(expired, configuration: config)
        }
        let empty = try await f.window(owner)
        XCTAssertEqual(empty, try DiagnosticLogWindow())
        XCTAssertTrue(f.console.values.isEmpty)
    }

    func testPreviousWriterUpgradesAndUnadmittedLogReplacementIsRejected() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let version = PrivateStore.diagnosticsWriterSchemaVersion
        let oldSchema = try StoreSchema(id: f.schema.id, version: version, minimumReadableVersion: 1)
        let old = try await f.storage.open(version: version)
        let eventID = RequestID(UUID())
        let legacyEvent = try f.event(from: f.append(code: 6))
        let legacyOwner = try f.owner(old, schema: oldSchema)
        _ = try await legacyOwner.write(.create(eventID, legacyEvent), expected: f.storage.revision(old),
            operation: legacyEvent.correlation, batchID: UUID(), deadline: f.storage.deadline)
        try await old.close()
        let reopened = try await f.open()
        let expected = try await f.storage.revision(reopened)
        let key = DiagnosticRecordKey.logWindow(scope: expected.scope, generations: expected.generations)
        let event = try f.event(from: f.append(code: 7))
        let record = try DiagnosticOwnerRecord(identity: key, generations: expected.generations,
            content: .logWindow(.init(current: [event])))
        let plan = try OwnerMutationPlan(id: UUID(), owner: .diagnostics, operation: event.correlation,
            scope: expected.scope, generations: expected.generations, deadline: f.storage.deadline,
            mutations: [.upsert(.diagnostic(record))])
        await expect(.userRejected) { _ = try await reopened.commit(.ownerChanges(plan), expectedRevision: expected) }
        let owner = try f.owner(reopened)
        let legacyKey = DiagnosticRecordKey(scope: f.storage.scope, kind: .event, id: eventID.rawValue)
        let legacyRecord = try await owner.read(legacyKey, generations: .init(), deadline: f.storage.deadline)
        XCTAssertEqual(legacyRecord?.value.content, .event(legacyEvent))
        let initial = try await f.window(owner)
        XCTAssertEqual(initial, try DiagnosticLogWindow())
        _ = try await f.workflow(owner).apply(f.append(code: 8), configuration: f.configuration())
        try await reopened.close()
        let legacy = PrivateStore(rootURL: f.storage.root, installationID: f.storage.installation, clock: f.storage.clock)
        let status = try await legacy.open(oldSchema)
        XCTAssertEqual(status, .unsupportedSchema(actualVersion: f.schema.version))
    }

    func testAccountGenerationChangeDoesNotImportThePriorLogWindow() async throws {
        let f = try LogFixture()
        defer { f.storage.cleanup() }
        let account = try Scope(installationID: f.storage.installation, accountID: .init(UUID()))
        let oldGeneration = ContextGenerations(account: .init(rawValue: 4))
        let newGeneration = ContextGenerations(account: .init(rawValue: 5))
        let store = try await f.open()
        let old = try f.owner(store, other: [account: oldGeneration])
        let request = try f.append(code: 19)
        let context = try f.makeContext(operation: request.operation, scope: account, generations: oldGeneration)
        let scoped = try DiagnosticLogRequest(change: request.change, context: context, operation: request.operation,
            batchID: request.batchID, deadline: request.deadline)
        _ = try await f.workflow(old).apply(scoped, configuration: f.configuration())
        let prior = try await old.logWindow(scope: account, generations: oldGeneration, deadline: f.storage.deadline)
        XCTAssertEqual(prior.current, [try f.event(from: request)])

        let current = try f.owner(store, other: [account: newGeneration])
        let separated = try await current.logWindow(scope: account, generations: newGeneration, deadline: f.storage.deadline)
        XCTAssertEqual(separated, try DiagnosticLogWindow())
        await expect(.staleGeneration) {
            _ = try await current.logWindow(scope: account, generations: oldGeneration, deadline: f.storage.deadline)
        }
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable, file: StaticString = #filePath,
                        line: UInt = #line, _ perform: () async throws -> Void) async {
        do {
            try await perform()
            XCTFail("Expected typed logging failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
        } catch {
            XCTFail("Unexpected error type", file: file, line: line)
        }
    }
}

private struct LogFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let schema: StoreSchema
    let console = LogFixtureConsole()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        storage = try ArtifactRepositoryFixture()
        schema = try StoreSchema(id: storage.schemaID, version: PrivateStore.diagnosticsLogWriterSchemaVersion,
            minimumReadableVersion: 1)
    }

    func open(fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        try await storage.open(version: schema.version, fault: fault)
    }

    func owner(_ store: PrivateStore, schema: StoreSchema? = nil,
               other: [Scope: ContextGenerations] = [:]) throws -> DiagnosticsRepository {
        let schema = schema ?? self.schema
        var scopes = other
        scopes[storage.scope] = .init()
        return try .init(installationID: storage.installation, schema: schema, store: store, files: storage.files,
            generations: ConfigurationGenerationFenceCoordinator(initial: scopes, clock: storage.clock),
            discovery: ResourceRecoveryStore(store: store, schema: schema, clock: storage.clock, protectedFiles: storage.files),
            clock: storage.clock, wallClock: { wall })
    }

    func workflow(_ owner: DiagnosticsRepository) -> LoggingAndRotation {
        .init(sink: RedactedLogSink(repository: owner, emit: { console.append($0) }))
    }

    func window(_ owner: DiagnosticsRepository) async throws -> DiagnosticLogWindow {
        try await owner.logWindow(scope: storage.scope, generations: .init(), deadline: storage.deadline)
    }

    func configuration(_ flags: [String: Bool] = [:], revision: UInt64 = 8) throws -> M18GlobalConfiguration {
        let scope = try SettingScope(identity: storage.scope)
        let id = ConfigSnapshotID(scope: storage.scope, schemaVersion: SettingSchema.v1Version,
            revision: .init(rawValue: revision))
        let settings = try flags.sorted(by: { $0.key < $1.key }).map { key, enabled in
            ConfigurationSetting(identity: .init(id: try SettingID(key), scope: scope),
                value: SettingValue(boolean: enabled), businessOwner: .diagnostics)
        }
        let snapshot = try ConfigSnapshot(id: id, scope: scope, settings: settings)
        let schema = try M18Settings.configurationSchema()
        XCTAssertTrue(schema.validateSnapshot(snapshot).isEmpty)
        return try M18GlobalConfiguration(snapshot: snapshot, expectedScope: scope, expectedRevision: id.revision)
    }

    func makeContext(operation: OperationIdentity, scope: Scope? = nil,
                     generations: ContextGenerations = .init()) throws -> FrozenContext {
        try FrozenContext(operationID: operation.operationID, scope: scope ?? storage.scope, configurationRevision: .init(rawValue: 8),
            generations: generations, deadline: .init(instant: wall.addingTimeInterval(30)), interactionPolicy: .foreground)
    }

    func request(_ change: DiagnosticLogRequest.Change, operation: OperationIdentity,
                 deadline: MonotonicDeadline? = nil) throws -> DiagnosticLogRequest {
        try .init(change: change, context: makeContext(operation: operation), operation: operation,
            batchID: UUID(), deadline: deadline ?? storage.deadline)
    }

    func append(code: UInt16) throws -> DiagnosticLogRequest {
        let operation = storage.newOperation()
        let event = try SanitizedEvent(category: .operation, code: .init(rawValue: code), correlation: operation, occurredAt: wall)
        return try request(.append(event), operation: operation)
    }

    func rotate(context: FrozenContext? = nil) throws -> DiagnosticLogRequest {
        let operation = context.map { OperationIdentity(operationID: $0.operationID, attemptID: .init(UUID())) }
            ?? storage.newOperation()
        return try .init(change: .rotate, context: context ?? makeContext(operation: operation),
            operation: operation, batchID: UUID(), deadline: storage.deadline)
    }

    func event(from request: DiagnosticLogRequest) throws -> SanitizedEvent {
        guard case .append(let event) = request.change else { throw CocoaError(.coderInvalidValue) }
        return event
    }
}

private final class LogFixtureConsole: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var values: [String] { lock.withLock { lines } }
    func append(_ text: String) { lock.withLock { lines.append(text) } }
}
