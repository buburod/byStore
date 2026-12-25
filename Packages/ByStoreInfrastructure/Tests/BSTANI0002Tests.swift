import ByStoreAnisetteRemote
import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreInfrastructure

@MainActor
final class BSTANI0002Tests: XCTestCase {
    func testRemoteVersionAndLegacyBothDeliverOnlyBoundedProviderFields() async throws {
        let fixture = try RemoteProviderFixture()
        let observation = RemoteConfigurationFixture(fixture.configuration)
        let headers = try fixture.headers()
        let additional = AnisetteHeaders.Entry(key: .locale, value: try ProviderHeaderValue(rawValue: "remote-locale-fixture"))
        let remote = RemoteTransportFixture(replies: [.fields(headers + [additional]), .fields(headers)])
        let client = fixture.client(transport: remote, configuration: observation)
        let query = RemoteHeaderQuery.providerState(scope: fixture.request.scope, identifier: fixture.identifier, state: fixture.lastGood)
        let current = try await client.headers(for: fixture.request, using: fixture.configuration, query: query)
        let legacy = try await client.headers(for: fixture.request, using: fixture.configuration, query: .legacy)
        XCTAssertEqual(current, legacy)
        XCTAssertEqual(current.value(for: .oneTimePassword)?.rawValue, "provider-otp-fixture")
        XCTAssertEqual(current.value(for: .machineID)?.rawValue, "provider-mid-fixture")
        XCTAssertNil(current.value(for: .locale))
        XCTAssertFalse(String(reflecting: current).contains("provider-otp-fixture"))
        XCTAssertFalse(String(reflecting: query).contains("last-good-fixture"))
        let events = await remote.events
        XCTAssertEqual(events, ["state", "legacy"])
        let endpoints = await remote.endpoints
        XCTAssertEqual(endpoints, [fixture.configuration.endpoint, fixture.configuration.endpoint])
    }

    func testOnlyExplicitUnsupportedVersionMayUseTheSameProviderLegacyRoute() async throws {
        let fixture = try RemoteProviderFixture()
        let observation = RemoteConfigurationFixture(fixture.configuration)
        let query = RemoteHeaderQuery.providerState(scope: fixture.request.scope, identifier: fixture.identifier, state: fixture.lastGood)
        let headers = try fixture.headers()

        let compatibility = RemoteTransportFixture(replies: [.unsupportedVersion, .fields(headers)])
        let supplied = try await fixture.client(transport: compatibility, configuration: observation)
            .headers(for: fixture.request, using: fixture.configuration, query: query)
        XCTAssertEqual(supplied, try AnisetteHeaders(entries: headers))
        let fallbackEvents = await compatibility.events
        XCTAssertEqual(fallbackEvents, ["state", "legacy"])

        let denying = RemoteTransportFixture(replies: [.rejected, .fields(headers)])
        await expect(.userRejected, fixture: fixture) {
            try await fixture.client(transport: denying, configuration: observation)
                .headers(for: fixture.request, using: fixture.configuration, query: query)
        }
        let rejectedEvents = await denying.events
        XCTAssertEqual(rejectedEvents, ["state"])
    }

    func testMissingAndDuplicateExchangeFieldsAreRejected() async throws {
        let fixture = try RemoteProviderFixture()
        let configuration = RemoteConfigurationFixture(fixture.configuration)
        let fields = try fixture.headers()
        let remote = RemoteTransportFixture(replies: [.fields([fields[0]]), .fields(fields + [fields[0]])])
        let client = fixture.client(transport: remote, configuration: configuration)
        for _ in 0..<2 {
            await expect(.invalidInput, fixture: fixture) {
                try await client.headers(for: fixture.request, using: fixture.configuration, query: .legacy)
            }
        }
        let events = await remote.events
        XCTAssertEqual(events, ["legacy", "legacy"])
    }

    func testLocalSelectionAndDifferentScopeFailBeforeTransport() async throws {
        let fixture = try RemoteProviderFixture()
        let local = try fixture.config(mode: .local)
        let transport = RemoteTransportFixture()
        let owner = RemoteConfigurationFixture(local)
        let client = fixture.client(transport: transport, configuration: owner)
        await expect(.unavailable, fixture: fixture) {
            try await client.headers(for: fixture.request, using: local, query: .legacy)
        }
        let wrongOperation = try RemoteProviderFixture(otherScope: true)
        await expect(.staleGeneration, fixture: wrongOperation) {
            try await client.headers(for: wrongOperation.request, using: fixture.configuration, query: .legacy)
        }
        await owner.change(to: fixture.configuration)
        let foreignState = RemoteHeaderQuery.providerState(scope: wrongOperation.request.scope,
            identifier: wrongOperation.identifier, state: wrongOperation.lastGood)
        await expect(.staleGeneration, fixture: fixture) {
            try await client.headers(for: fixture.request, using: fixture.configuration, query: foreignState)
        }
        let events = await transport.events
        XCTAssertTrue(events.isEmpty)
    }

    func testProvisioningUsesTheBoundConnectionAndReturnsAnUncommittedCandidate() async throws {
        let fixture = try RemoteProviderFixture()
        let owner = RemoteConfigurationFixture(fixture.configuration)
        let connection = RemoteConnectionFixture(operation: fixture.request.operation,
            messages: [.requestStart, .requestIdentifier, .challenge(fixture.challenge), .completed(fixture.candidate)])
        let transport = RemoteTransportFixture(connection: connection)
        let result = try await fixture.client(transport: transport, configuration: owner).provision(
            for: fixture.request, using: fixture.configuration, identifier: fixture.identifier, start: fixture.start
        ) { challenge in
            guard challenge == fixture.challenge else { throw RemoteFixtureError.unexpectedPayload }
            return fixture.confirmation
        }
        XCTAssertEqual(result, fixture.candidate)
        XCTAssertEqual(fixture.lastGood, Data("last-good-fixture".utf8))
        let events = await connection.events
        XCTAssertEqual(events, ["receive", "start", "receive", "identifier", "receive", "finish", "receive", "close"])
    }

    func testMalformedProvisioningDoesNotFinishAndClosesExactConnection() async throws {
        let fixture = try RemoteProviderFixture()
        let owner = RemoteConfigurationFixture(fixture.configuration)
        let connection = RemoteConnectionFixture(operation: fixture.request.operation,
            messages: [.requestIdentifier, .requestIdentifier, .completed(fixture.candidate)])
        let transport = RemoteTransportFixture(connection: connection)
        await expect(.invalidInput, fixture: fixture) {
            try await fixture.client(transport: transport, configuration: owner).provision(
                for: fixture.request, using: fixture.configuration, identifier: fixture.identifier, start: fixture.start
            ) { _ in throw RemoteFixtureError.unexpectedPayload }
        }
        let events = await connection.events
        XCTAssertEqual(events, ["receive", "identifier", "receive", "close"])
    }

    func testMismatchedConnectionRequiresReconciliationWithoutForeignCleanup() async throws {
        let fixture = try RemoteProviderFixture()
        let other = try RemoteProviderFixture(otherScope: true)
        let owner = RemoteConfigurationFixture(fixture.configuration)
        let connection = RemoteConnectionFixture(operation: other.request.operation, messages: [])
        let transport = RemoteTransportFixture(connection: connection)
        do {
            _ = try await fixture.client(transport: transport, configuration: owner).provision(
                for: fixture.request, using: fixture.configuration, identifier: fixture.identifier, start: fixture.start
            ) { _ in throw RemoteFixtureError.unexpectedPayload }
            XCTFail("Expected reconciliation of the original request")
        } catch let failure as ProviderAcquisitionRecoveryFailure {
            XCTAssertEqual(failure.primaryFailure.code, .staleGeneration)
            XCTAssertEqual(failure.primaryFailure.effectCertainty, .unknown)
            XCTAssertEqual(failure.attemptID, fixture.request.operation.attemptID)
        }
        let events = await connection.events
        XCTAssertTrue(events.isEmpty)
    }

    func testStaleGenerationAfterReceiveStopsDisclosureAndCloses() async throws {
        let fixture = try RemoteProviderFixture()
        let owner = RemoteConfigurationFixture(fixture.configuration)
        let changed = try fixture.config(generation: 2)
        let connection = RemoteConnectionFixture(operation: fixture.request.operation, messages: [.requestIdentifier],
                                                 afterReceive: { await owner.change(to: changed) })
        let transport = RemoteTransportFixture(connection: connection)
        await expect(.staleGeneration, fixture: fixture) {
            try await fixture.client(transport: transport, configuration: owner).provision(
                for: fixture.request, using: fixture.configuration, identifier: fixture.identifier, start: fixture.start
            ) { _ in throw RemoteFixtureError.unexpectedPayload }
        }
        let events = await connection.events
        XCTAssertEqual(events, ["receive", "close"])
    }

    func testCancellationAndExpiryPreventDeliveryOfRemoteFields() async throws {
        let fixture = try RemoteProviderFixture()
        let owner = RemoteConfigurationFixture(fixture.configuration)
        let fields = try fixture.headers()
        let cancelled = RemoteTransportFixture(replies: [.fields(fields)], afterRead: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let client = fixture.client(transport: cancelled, configuration: owner)
        let observer = Task { try await client.headers(for: fixture.request, using: fixture.configuration, query: .legacy) }
        await expect(.cancelled, fixture: fixture) { try await observer.value }
        let cancellationEvents = await cancelled.events
        XCTAssertEqual(cancellationEvents, ["legacy"])

        let late = RemoteTransportFixture(replies: [.fields(fields)], afterRead: {
            fixture.clock.advance(to: fixture.request.deadline.instant)
        })
        await expect(.deadlineExceeded, fixture: fixture) {
            try await fixture.client(transport: late, configuration: owner)
                .headers(for: fixture.request, using: fixture.configuration, query: .legacy)
        }
        let lateEvents = await late.events
        XCTAssertEqual(lateEvents, ["legacy"])
    }

    func testOversizedMaterialIsRejectedAndCleanupCannotEraseThePrimaryError() async throws {
        let fixture = try RemoteProviderFixture()
        let owner = RemoteConfigurationFixture(fixture.configuration)
        let connection = RemoteConnectionFixture(operation: fixture.request.operation,
            messages: [.requestIdentifier, .requestStart, .challenge(Data(count: RemoteAnisetteClient.maximumPayloadBytes + 1))],
            failClose: true)
        let transport = RemoteTransportFixture(connection: connection)
        let client = fixture.client(transport: transport, configuration: owner)
        XCTAssertEqual(RemoteAnisetteClient.maximumPayloadBytes, ScopedVault.maximumSecretBytes)
        do {
            _ = try await client.provision(
                for: fixture.request, using: fixture.configuration, identifier: fixture.identifier, start: fixture.start
            ) { _ in throw RemoteFixtureError.unexpectedPayload }
            XCTFail("Expected primary and cleanup failures")
        } catch let failure as ProviderCleanupRecoveryFailure {
            XCTAssertEqual(failure.primaryFailure.code, .invalidInput)
            XCTAssertEqual(failure.cleanupFailure.code, .unknownOutcome)
            XCTAssertEqual(failure.cleanupFailure.effectCertainty, .unknown)
            XCTAssertFalse(String(reflecting: failure).contains("private-remote-fixture"))
        }
        let events = await connection.events
        XCTAssertEqual(events, ["receive", "identifier", "receive", "start", "receive", "close"])
    }

    func testAmbiguousOpenAndFinalSubmissionRetainTheirOriginalAttempt() async throws {
        let fixture = try RemoteProviderFixture()
        let owner = RemoteConfigurationFixture(fixture.configuration)
        let connection = RemoteConnectionFixture(operation: fixture.request.operation,
            messages: [.requestIdentifier, .requestStart, .challenge(fixture.challenge)], failFinish: true)
        let ambiguousOpen = RemoteTransportFixture()
        let ambiguousFinish = RemoteTransportFixture(connection: connection)
        for transport in [ambiguousOpen, ambiguousFinish] {
            do {
                _ = try await fixture.client(transport: transport, configuration: owner).provision(
                    for: fixture.request, using: fixture.configuration, identifier: fixture.identifier, start: fixture.start
                ) { _ in fixture.confirmation }
                XCTFail("Expected reconciliation without an inferred result")
            } catch let failure as ProviderAcquisitionRecoveryFailure {
                XCTAssertEqual(failure.operationID, fixture.request.operation.operationID)
                XCTAssertEqual(failure.attemptID, fixture.request.operation.attemptID)
                XCTAssertEqual(failure.primaryFailure.code, .unknownOutcome)
                XCTAssertEqual(failure.primaryFailure.effectCertainty, .unknown)
                XCTAssertEqual(failure.primaryFailure.recoveryAction, .reconcileEffect)
            }
            let calls = await transport.events
            XCTAssertEqual(calls, ["open"])
        }
        let events = await connection.events
        XCTAssertEqual(events, ["receive", "identifier", "receive", "start", "receive", "finish", "close"])
    }

    private func expect<T>(
        _ code: FailureCode, fixture: RemoteProviderFixture, file: StaticString = #filePath, line: UInt = #line,
        _ effect: () async throws -> T
    ) async {
        do {
            _ = try await effect()
            XCTFail("Expected a typed remote failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            XCTAssertEqual(failure?.attemptID, fixture.request.operation.attemptID, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-remote-fixture"), file: file, line: line)
        }
    }
}

private struct RemoteProviderFixture: Sendable {
    let request: AnisetteRequest
    let configuration: ProviderConfiguration
    let clock = RemoteFixtureClock()
    let identifier = Data(repeating: 3, count: 16)
    let lastGood = Data("last-good-fixture".utf8)
    let start = Data([1, 2, 3])
    let challenge = Data([4, 5, 6])
    let confirmation = RemoteProvisioningConfirmation(message: Data([7]), token: Data([8]))
    let candidate = Data([9, 10])

    init(otherScope: Bool = false) throws {
        let scope = ProviderScope(installationID: InstallationID(UUID()), owner: .account(AccountID(UUID())),
            revision: ProviderRevision(providerID: ProviderID("private-remote-fixture"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 1), generation: ProviderGeneration(rawValue: 1)))
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
        request = try AnisetteRequest(operation: OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID())),
            scope: scope, purpose: AnisettePurpose(rawValue: "test"), deadline: deadline)
        guard let endpoint = URL(string: otherScope ? "https://other.invalid/" : "https://private-remote-fixture.invalid/") else {
            throw RemoteFixtureError.unexpectedPayload
        }
        configuration = try ProviderConfiguration(scope: scope, mode: .remote, endpoint: ProviderEndpoint(url: endpoint),
            metadataPolicy: .authenticatedOnly, headerOverrides: ProviderHeaderOverrides(),
            consent: .approved(DecisionID(UUID())), deadline: deadline)
    }

    func config(mode: AnisetteProviderMode = .remote, generation: UInt64 = 1) throws -> ProviderConfiguration {
        let scope = request.scope
        return try ProviderConfiguration(scope: ProviderScope(installationID: scope.installationID, owner: scope.owner,
            revision: ProviderRevision(providerID: scope.providerID, configurationRevision: scope.revision.configurationRevision,
                                       generation: ProviderGeneration(rawValue: generation))),
            mode: mode, endpoint: configuration.endpoint, metadataPolicy: configuration.metadataPolicy,
            headerOverrides: configuration.headerOverrides, consent: configuration.consent, deadline: configuration.deadline)
    }

    func headers() throws -> [AnisetteHeaders.Entry] {
        [AnisetteHeaders.Entry(key: .oneTimePassword, value: try ProviderHeaderValue(rawValue: "provider-otp-fixture")),
         AnisetteHeaders.Entry(key: .machineID, value: try ProviderHeaderValue(rawValue: "provider-mid-fixture"))]
    }

    func client(transport: RemoteTransportFixture, configuration: RemoteConfigurationFixture) -> RemoteAnisetteClient {
        RemoteAnisetteClient(transport: transport, clock: clock, currentConfiguration: { _ in await configuration.current })
    }
}

private enum RemoteFixtureError: Error { case unexpectedPayload, unexpectedCall, cleanup }

private final class RemoteFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = MonotonicInstant(uptimeNanoseconds: 1)

    func now() -> MonotonicInstant { lock.withLock { current } }
    func advance(to next: MonotonicInstant) { lock.withLock { current = next } }
}

private actor RemoteConfigurationFixture {
    private(set) var current: ProviderConfiguration
    init(_ initial: ProviderConfiguration) { current = initial }
    func change(to configuration: ProviderConfiguration) { current = configuration }
}

private actor RemoteTransportFixture: RemoteAnisetteTransport {
    private(set) var events: [String] = []
    private(set) var endpoints: [ProviderEndpoint] = []
    private var replies: [RemoteHeaderReply]
    private let connection: RemoteConnectionFixture?
    private let afterRead: @Sendable () -> Void

    init(
        replies: [RemoteHeaderReply] = [], connection: RemoteConnectionFixture? = nil,
        afterRead: @escaping @Sendable () -> Void = {}
    ) {
        self.replies = replies
        self.connection = connection
        self.afterRead = afterRead
    }

    func readHeaders(
        _ query: RemoteHeaderQuery, endpoint: ProviderEndpoint, request: AnisetteRequest, deadline: MonotonicDeadline
    ) throws -> RemoteHeaderReply {
        switch query {
        case .legacy: events.append("legacy")
        case .providerState: events.append("state")
        }
        endpoints.append(endpoint)
        guard !replies.isEmpty else { throw RemoteFixtureError.unexpectedCall }
        afterRead()
        return replies.removeFirst()
    }

    func openProvisioning(
        endpoint: ProviderEndpoint, request: AnisetteRequest, deadline: MonotonicDeadline
    ) throws -> any RemoteProvisioningConnection {
        events.append("open")
        endpoints.append(endpoint)
        guard let connection else { throw RemoteFixtureError.unexpectedCall }
        return connection
    }
}

private actor RemoteConnectionFixture: RemoteProvisioningConnection {
    nonisolated let operation: OperationIdentity
    private(set) var events: [String] = []
    private var messages: [RemoteProvisioningMessage]
    private let afterReceive: @Sendable () async -> Void
    private let failClose: Bool
    private let failFinish: Bool

    init(
        operation: OperationIdentity, messages: [RemoteProvisioningMessage], failClose: Bool = false, failFinish: Bool = false,
        afterReceive: @escaping @Sendable () async -> Void = {}
    ) {
        self.operation = operation
        self.messages = messages
        self.failClose = failClose
        self.failFinish = failFinish
        self.afterReceive = afterReceive
    }

    func receive(deadline: MonotonicDeadline) async throws -> RemoteProvisioningMessage {
        events.append("receive")
        guard !messages.isEmpty else { throw RemoteFixtureError.unexpectedCall }
        let reply = messages.removeFirst()
        await afterReceive()
        return reply
    }

    func send(_ reply: RemoteProvisioningReply, deadline: MonotonicDeadline) throws {
        switch reply {
        case .identifier: events.append("identifier")
        case .start: events.append("start")
        case .finish:
            events.append("finish")
            if failFinish { throw RemoteFixtureError.unexpectedPayload }
        }
    }

    func close() throws {
        events.append("close")
        if failClose { throw RemoteFixtureError.cleanup }
    }
}
