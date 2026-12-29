import ByStoreAnisetteRemote
import ByStoreDomain
import ByStoreInfrastructure
import Foundation
import XCTest

@MainActor final class T03ContractAcceptanceTests: XCTestCase {
    func testEndpointPolicyAndLiveOperatorDecisionPrecedeTransport() async throws {
        let f = try AcceptanceProviderFixture()
        for address in ["http://fixture.invalid/", "ws://fixture.invalid/", "https://u@fixture.invalid/",
                        "wss://fixture.invalid/#private-sentinel"] {
            XCTAssertThrowsError(try ProviderEndpoint(url: XCTUnwrap(URL(string: address)))) { error in
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
                XCTAssertFalse(String(reflecting: error).contains("private-sentinel"))
            }
        }
        let https = try f.route("https://fixture.invalid/headers")
        _ = try f.route("wss://fixture.invalid/provision")
        XCTAssertThrowsError(try f.route("https://fixture.invalid/headers", consent: .notGranted)) { error in
            XCTAssertEqual((error as? Failure)?.code, .userRejected)
        }
        let other = try f.route("https://other.invalid/headers")
        let peer = AcceptanceProviderPeer(otp: ["synthetic-otp-a"])
        let unauthorized = RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in other })
        await expect(.staleGeneration) { _ = try await unauthorized.headers(for: f.request, using: https, query: .legacy) }
        let absentReads = await peer.reads
        XCTAssertTrue(absentReads.isEmpty)
        let authorized = RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in https })
        _ = try await authorized.headers(for: f.request, using: https, query: .legacy)
        let admitted = await peer.reads
        XCTAssertEqual(admitted, [.init(endpoint: https.endpoint, operation: f.request.operation, state: false)])
    }

    func testWSSProvisioningStaysBoundToSelectedPeerThroughSingleCleanup() async throws {
        let f = try AcceptanceProviderFixture()
        let route = try f.route("wss://fixture.invalid/provision")
        let expected = Data([0x41, 0x42])
        let connection = AcceptanceProviderConnection(operation: f.request.operation, messages: [
            .requestIdentifier, .requestStart, .challenge(Data([0x19])), .completed(expected)
        ])
        let peer = AcceptanceProviderPeer(otp: [], connection: connection)
        let client = RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in route })
        let proposed = try await client.provision(for: f.request, using: route, identifier: Data(repeating: 3, count: 16),
            start: Data([0x10])) { challenge in
                XCTAssertEqual(challenge, Data([0x19]))
                return .init(message: Data([0x20]), token: Data([0x21]))
            }
        XCTAssertEqual(proposed, expected)
        let sent = await connection.sent
        let closed = await connection.closed
        let opened = await peer.opened
        XCTAssertEqual(sent, [Data(repeating: 3, count: 16), Data([0x10]), Data([0x20, 0x21])])
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(opened, [.init(endpoint: route.endpoint, operation: f.request.operation, state: false)])
    }

    func testNewAndReusedStateReceiveFreshOTPFromTheirExactExchange() async throws {
        let f = try AcceptanceProviderFixture()
        let route = try f.route("https://fixture.invalid/headers")
        let retained = try f.state(.ready)
        let next = try f.nextRequest()
        let peer = AcceptanceProviderPeer(otp: ["synthetic-otp-original", "synthetic-otp-next"])
        let adapter = RemoteAnisetteAdapter(clock: f.clock, authorize: { _, _ in f.generations },
            readState: { request in request.operation == f.request.operation ? nil : retained },
            exchange: { request, config, existing in
                let client = RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in route })
                let query: RemoteHeaderQuery
                if let existing {
                    XCTAssertEqual(existing, retained)
                    query = .providerState(scope: existing.scope, identifier: Data(repeating: 4, count: 16), state: Data([0x31]))
                } else { query = .legacy }
                return try await client.headers(for: request, using: config, query: query)
            })
        let original = try await adapter.headers(for: f.request, using: route, expectedGenerations: f.generations)
        let renewed = try await adapter.headers(for: next, using: route, expectedGenerations: f.generations)
        XCTAssertEqual(original.value(for: .oneTimePassword)?.rawValue, "synthetic-otp-original")
        XCTAssertEqual(renewed.value(for: .oneTimePassword)?.rawValue, "synthetic-otp-next")
        XCTAssertNotEqual(original, renewed)
        XCTAssertFalse(String(reflecting: renewed).contains("synthetic-otp-next"))
        let reads = await peer.reads
        XCTAssertEqual(reads, [.init(endpoint: route.endpoint, operation: f.request.operation, state: false),
                               .init(endpoint: route.endpoint, operation: next.operation, state: true)])
    }

    func testQuarantinedAndForeignStateNeverReachAnExchange() async throws {
        let f = try AcceptanceProviderFixture()
        let route = try f.route("https://fixture.invalid/headers")
        let foreign = try AcceptanceProviderFixture(account: 70)
        for (state, code) in [(try f.state(.quarantined), FailureCode.unavailable),
                              (try foreign.state(.ready), .staleGeneration)] {
            let adapter = RemoteAnisetteAdapter(clock: f.clock, authorize: { _, _ in f.generations },
                readState: { _ in state }, exchange: { _, _, _ in
                    XCTFail("Unverified state reached the client")
                    throw CocoaError(.fileReadUnknown)
                })
            await expect(code) { _ = try await adapter.headers(for: f.request, using: route, expectedGenerations: f.generations) }
        }
    }

    func testExplicitVersionFallbackStaysOnTheSameAuthorizedOperator() async throws {
        let f = try AcceptanceProviderFixture()
        let route = try f.route("https://fixture.invalid/headers")
        let peer = AcceptanceProviderPeer(otp: ["synthetic-legacy-otp"], unsupportedFirst: true)
        let client = RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in route })
        let result = try await client.headers(for: f.request, using: route,
            query: .providerState(scope: f.request.scope, identifier: Data(repeating: 7, count: 16), state: Data([0x33])))
        XCTAssertEqual(result.value(for: .oneTimePassword)?.rawValue, "synthetic-legacy-otp")
        let reads = await peer.reads
        XCTAssertEqual(reads, [.init(endpoint: route.endpoint, operation: f.request.operation, state: true),
                               .init(endpoint: route.endpoint, operation: f.request.operation, state: false)])
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

struct AcceptanceProviderFixture: Sendable {
    struct Clock: MonotonicClock { func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) } }
    let clock = Clock()
    let request: AnisetteRequest
    let generations = ContextGenerations(account: .init(rawValue: 7), session: .init(rawValue: 11))

    init(account: UInt8 = 2) throws {
        let scope = ProviderScope(installationID: .init(Self.id(1)), owner: .account(.init(Self.id(account))),
            revision: .init(providerID: .init("private-sentinel-operator"), configurationRevision: .init(rawValue: 3),
                            generation: .init(rawValue: 5)))
        request = try .init(operation: .init(operationID: .init(Self.id(10)), attemptID: .init(Self.id(11))),
            scope: scope, purpose: .init(rawValue: "validation-fixture"), deadline: .init(instant: .init(uptimeNanoseconds: 40)))
    }

    func nextRequest() throws -> AnisetteRequest {
        try .init(operation: .init(operationID: .init(Self.id(12)), attemptID: .init(Self.id(13))),
            scope: request.scope, purpose: request.purpose, deadline: request.deadline)
    }

    func route(_ endpoint: String, consent: ProviderConsent = .approved(.init(Self.id(40)))) throws -> ProviderConfiguration {
        try .init(scope: request.scope, mode: .remote, endpoint: ProviderEndpoint(url: XCTUnwrap(URL(string: endpoint))),
            metadataPolicy: .authenticatedOnly, headerOverrides: .init(), consent: consent, deadline: request.deadline)
    }

    func state(_ status: ADIProvisioningStatus) throws -> ProviderStateSnapshot {
        let scope = try request.scope.protectedStorageScope()
        let reference: (UInt8) -> SecretRef = { index in
            SecretRef(id: Self.id(index), owner: .anisette, purpose: .providerState, scope: scope,
                      generations: generations, protectionClass: .providerState)
        }
        return try .init(stateID: .init(Self.id(20)), scope: request.scope, revision: .init(rawValue: 1),
            provisioningStatus: status, adiIdentifierReference: status == .ready ? reference(21) : nil,
            adiBlobReference: status == .ready ? reference(22) : nil, libraryManifestDigest: nil, protectedGenerations: generations)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, value))
    }
}

actor AcceptanceProviderPeer: RemoteAnisetteTransport {
    struct Read: Equatable, Sendable {
        let endpoint: ProviderEndpoint
        let operation: OperationIdentity
        let state: Bool
    }

    private var otp: [String]
    private var unsupportedFirst: Bool
    private let connection: AcceptanceProviderConnection?
    private(set) var reads: [Read] = []
    private(set) var opened: [Read] = []

    init(otp: [String], unsupportedFirst: Bool = false, connection: AcceptanceProviderConnection? = nil) {
        self.otp = otp
        self.unsupportedFirst = unsupportedFirst
        self.connection = connection
    }

    func readHeaders(_ query: RemoteHeaderQuery, endpoint: ProviderEndpoint, request: AnisetteRequest,
                     deadline: MonotonicDeadline) async throws -> RemoteHeaderReply {
        let retained: Bool
        switch query {
        case .legacy: retained = false
        case .providerState: retained = true
        }
        reads.append(.init(endpoint: endpoint, operation: request.operation, state: retained))
        if unsupportedFirst { unsupportedFirst = false; return .unsupportedVersion }
        guard !otp.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return try .fields([.init(key: .machineID, value: .init(rawValue: "synthetic-mid")),
                            .init(key: .oneTimePassword, value: .init(rawValue: otp.removeFirst()))])
    }

    func openProvisioning(endpoint: ProviderEndpoint, request: AnisetteRequest,
                          deadline: MonotonicDeadline) async throws -> any RemoteProvisioningConnection {
        opened.append(.init(endpoint: endpoint, operation: request.operation, state: false))
        return try XCTUnwrap(connection)
    }
}

actor AcceptanceProviderConnection: RemoteProvisioningConnection {
    let operation: OperationIdentity
    private var messages: [RemoteProvisioningMessage]
    private(set) var sent: [Data] = []
    private(set) var closed = 0

    init(operation: OperationIdentity, messages: [RemoteProvisioningMessage]) {
        self.operation = operation
        self.messages = messages
    }

    func receive(deadline: MonotonicDeadline) async throws -> RemoteProvisioningMessage {
        guard !messages.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return messages.removeFirst()
    }

    func send(_ reply: RemoteProvisioningReply, deadline: MonotonicDeadline) async throws {
        switch reply {
        case .identifier(let identifier): sent.append(identifier)
        case .start(let start): sent.append(start)
        case .finish(let result): sent.append(result.message + result.token)
        }
    }

    func close() async throws { closed += 1 }
}
