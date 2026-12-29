import ByStoreAnisetteRemote
import ByStoreDomain
import ByStoreInfrastructure
import Foundation
import XCTest

@MainActor final class BSTVAL0013Tests: XCTestCase {
    func testRemoteReadFaultKeepsProtectedStoreErrorAndDoesNotReachTransport() async throws {
        let f = try AcceptanceProviderFixture()
        let route = try f.route("https://fixture.invalid/headers")
        let peer = AcceptanceProviderPeer(otp: ["unreachable"])
        let adapter = RemoteAnisetteAdapter(clock: f.clock, authorize: { _, _ in f.generations },
            readState: { _ in throw NSError(domain: "private-sentinel-store", code: 9) },
            exchange: { request, configuration, _ in
                try await RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in route })
                    .headers(for: request, using: configuration, query: .legacy)
            })
        do {
            _ = try await adapter.headers(for: f.request, using: route, expectedGenerations: f.generations)
            XCTFail("Expected typed protected-store failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.domain, .persistence)
            XCTAssertEqual(failure.operationID, f.request.operation.operationID)
            XCTAssertEqual(failure.attemptID, f.request.operation.attemptID)
            XCTAssertFalse(String(describing: failure).contains("private-sentinel"))
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"))
        }
        let calls = await peer.reads
        XCTAssertTrue(calls.isEmpty)
    }

    func testUnboundedOrWrongScopeStateDiesBeforeThePeerRead() async throws {
        let f = try AcceptanceProviderFixture()
        let foreign = try AcceptanceProviderFixture(account: 99)
        let route = try f.route("https://fixture.invalid/headers")
        let peer = AcceptanceProviderPeer(otp: ["unreachable"])
        let client = RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in route })
        let identifier = Data(repeating: 2, count: 16)
        let invalid = [
            (RemoteHeaderQuery.providerState(scope: foreign.request.scope, identifier: identifier, state: Data([1])),
             FailureCode.staleGeneration),
            (.providerState(scope: f.request.scope, identifier: identifier,
                state: Data(repeating: 1, count: RemoteAnisetteClient.maximumPayloadBytes + 1)), .invalidInput)
        ]
        for (query, expected) in invalid {
            do {
                _ = try await client.headers(for: f.request, using: route, query: query)
                XCTFail("Expected a bounded scope failure")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, expected)
                XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"))
            }
        }
        let calls = await peer.reads
        XCTAssertTrue(calls.isEmpty)
    }

    func testPreDispatchCancellationDoesNotOpenAProvisioningConnection() async throws {
        let f = try AcceptanceProviderFixture()
        let route = try f.route("wss://fixture.invalid/provision")
        let peer = AcceptanceProviderPeer(otp: [])
        let client = RemoteAnisetteClient(transport: peer, clock: f.clock, currentConfiguration: { _ in route })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.provision(for: f.request, using: route, identifier: Data(repeating: 2, count: 16),
                start: Data([1]), confirm: { _ in
                    XCTFail("An already cancelled attempt cannot present confirmation")
                    return .init(message: Data([1]), token: Data([2]))
                })
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.operationID, f.request.operation.operationID)
        }
        let calls = await peer.opened
        XCTAssertTrue(calls.isEmpty)
    }
}
