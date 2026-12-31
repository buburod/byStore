import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTVAL0044Tests: XCTestCase {
    func testFreshAndRetainedStateUseDistinctScopedLeasesAndReleaseExactly() async throws {
        let f = try Cell()
        let peer = Peer()
        let flow = f.flow(peer: peer)
        let first = try await flow.acquire(f.first, matching: f.status)
        try first.validate(request: f.first, currentScope: f.scope, at: f.clock.now())
        let whileBorrowed = await flow.isQuiescent
        XCTAssertFalse(whileBorrowed)
        await expect(.unavailable, operation: f.next.operation) {
            _ = try await flow.acquire(f.next, matching: f.status)
        }
        try await flow.release(first)

        let reused = try await flow.acquire(f.next, matching: f.status)
        try reused.validate(request: f.next, currentScope: f.scope, at: f.clock.now())
        XCTAssertNotEqual(first.leaseID, reused.leaseID)
        XCTAssertNotEqual(first.headers, reused.headers)
        await expect(.staleGeneration, operation: f.next.operation) {
            try reused.validate(request: f.first, currentScope: f.scope, at: f.clock.now())
        }
        try await flow.release(reused)
        try await flow.release(reused)
        let afterRelease = await flow.isQuiescent
        XCTAssertTrue(afterRelease)

        let reads = await peer.reads
        XCTAssertEqual(reads, [
            .init(operation: f.first.operation, endpoint: f.route.endpoint, retained: false),
            .init(operation: f.next.operation, endpoint: f.route.endpoint, retained: true)
        ])
        XCTAssertFalse(String(reflecting: reused).contains(Cell.privateValue))
    }

    func testUnavailableOwnerChangedOperatorAndLocalModeCannotDispatch() async throws {
        let f = try Cell()
        let peer = Peer()
        let changed = try f.configuration("https://alternate.fixture.invalid/anisette")
        await expect(.unavailable, operation: f.first.operation) {
            _ = try await f.flow(peer: peer, current: { _ in nil }).acquire(f.first, matching: f.status)
        }
        await expect(.staleGeneration, operation: f.first.operation) {
            let flow = f.flow(peer: peer, current: { _ in f.plan(selecting: changed) })
            _ = try await flow.acquire(f.first, matching: f.status)
        }
        let local = try f.configuration("https://provider.fixture.invalid/anisette", mode: .local)
        await expect(.unavailable, operation: f.first.operation) {
            _ = try await f.flow(peer: peer, current: { _ in f.plan(selecting: local) })
                .acquire(f.first, matching: f.status)
        }
        let reads = await peer.reads
        XCTAssertTrue(reads.isEmpty)
    }

    func testDeniedMalformedAndExpiredResponsesNeverRotateOrPublish() async throws {
        let f = try Cell()
        for (result, code) in [(Peer.Result.denied, FailureCode.userRejected), (.malformed, .invalidInput), (.expired, .deadlineExceeded)] {
            let peer = Peer(result)
            let flow = f.flow(peer: peer)
            await expect(code, operation: f.first.operation) {
                _ = try await flow.acquire(f.first, matching: f.status)
            }
            let reads = await peer.reads
            XCTAssertEqual(reads.count, 1)
            XCTAssertEqual(reads.first?.endpoint, f.route.endpoint)
            let drained = await flow.isQuiescent
            XCTAssertTrue(drained)
        }
    }

    func testGenerationAndCancellationAfterExchangeDoNotDeliverHeaders() async throws {
        let f = try Cell()
        for cancel in [false, true] {
            let peer = Peer(cancel ? .cancelled : .stale)
            let flow = f.flow(peer: peer)
            await expect(cancel ? .cancelled : .staleGeneration, operation: f.first.operation) {
                let read = Task { try await flow.acquire(f.first, matching: f.status) }
                _ = try await read.value
            }
            let reads = await peer.reads
            XCTAssertEqual(reads.count, 1)
            let drained = await flow.isQuiescent
            XCTAssertTrue(drained)
        }
    }

    func testUncertainCleanupRemainsBoundToTheOriginalExchange() async throws {
        let f = try Cell()
        let peer = Peer(.unresolved)
        let flow = f.flow(peer: peer)
        do {
            _ = try await flow.acquire(f.first, matching: f.status)
            XCTFail("Expected original-resource recovery")
        } catch let failure as ProviderCleanupRecoveryFailure {
            XCTAssertEqual(failure.primaryFailure.operationID, f.first.operation.operationID)
            XCTAssertEqual(failure.cleanupFailure.attemptID, f.first.operation.attemptID)
            XCTAssertEqual(failure.recoveryResourceID, Peer.resource)
            XCTAssertFalse(String(reflecting: failure).contains(Cell.privateValue))
        }
        await expect(.unavailable, operation: f.next.operation) {
            _ = try await flow.acquire(f.next, matching: f.status)
        }
        await expect(.staleGeneration, operation: f.next.operation) {
            try await flow.reconcileAcquisition(f.next)
        }
        try await flow.reconcileAcquisition(f.first)
        let recovered = await peer.recovered
        XCTAssertEqual(recovered, [f.first.operation])
        let reads = await peer.reads
        XCTAssertEqual(reads, [.init(operation: f.first.operation, endpoint: f.route.endpoint, retained: false)])
        let drained = await flow.isQuiescent
        XCTAssertTrue(drained)
    }

    private func expect(_ code: FailureCode, operation: OperationIdentity,
                        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected bound failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let id = failure.operationID { XCTAssertEqual(id, operation.operationID, file: file, line: line) }
            XCTAssertFalse(String(reflecting: failure).contains(Cell.privateValue), file: file, line: line)
        } catch {
            XCTFail("Unexpected failure type", file: file, line: line)
        }
    }
}

private struct Cell: Sendable {
    static let privateValue = "provider-qa-private-fixture"

    struct Clock: MonotonicClock {
        func now() -> MonotonicInstant { .init(uptimeNanoseconds: 50) }
    }

    let clock = Clock()
    let scope: ProviderScope
    let route: ProviderConfiguration
    let alternate: ProviderConfiguration
    let status: ProviderRuntimeStatus
    let first: AnisetteRequest
    let next: AnisetteRequest
    let retained: ProviderStateSnapshot
    let generations = ContextGenerations(account: .init(rawValue: 3), session: .init(rawValue: 7))

    init() throws {
        let installation = InstallationID(UUID())
        scope = ProviderScope(installationID: installation, owner: .account(.init(UUID())),
            revision: .init(providerID: .init(Self.privateValue), configurationRevision: .init(rawValue: 11),
                            generation: .init(rawValue: 13)))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100))
        let purpose = try AnisettePurpose(rawValue: "remote-validation")
        first = try .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
                          scope: scope, purpose: purpose, deadline: deadline)
        next = try .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
                         scope: scope, purpose: purpose, deadline: deadline)
        route = try Self.route("https://provider.fixture.invalid/anisette", scope: scope, deadline: deadline)
        alternate = try Self.route("https://alternate.fixture.invalid/anisette", scope: scope, deadline: deadline)
        status = try ProviderRuntimeStatus(scope: scope, revision: .init(rawValue: 17), generations: generations,
            selection: .remote(rowID: UUID(), providerID: scope.providerID), availability: .available,
            localCapability: .unknown, endpointDigest: ProviderRegistryEndpoint(route.endpoint.url.absoluteString).digest,
            registryID: ConfigSnapshotID(scope: Scope(installationID: installation),
                schemaVersion: 1, revision: .init(rawValue: 19)), requiresDrain: true)
        let protectedScope = try scope.protectedStorageScope()
        let exactGenerations = generations
        func reference() -> SecretRef {
            .init(id: UUID(), owner: .anisette, purpose: .providerState, scope: protectedScope,
                  generations: exactGenerations, protectionClass: .providerState)
        }
        retained = try .init(stateID: .init(UUID()), scope: scope, revision: .init(rawValue: 1),
            provisioningStatus: .ready, adiIdentifierReference: reference(), adiBlobReference: reference(),
            libraryManifestDigest: nil, protectedGenerations: generations)
    }

    func configuration(_ address: String, mode: AnisetteProviderMode = .remote) throws -> ProviderConfiguration {
        try Self.route(address, scope: scope, deadline: first.deadline, mode: mode)
    }

    private static func route(_ address: String, scope: ProviderScope, deadline: MonotonicDeadline,
                              mode: AnisetteProviderMode = .remote) throws -> ProviderConfiguration {
        let endpoint = try ProviderEndpoint(url: XCTUnwrap(URL(string: address)))
        return try ProviderConfiguration(scope: scope, mode: mode, endpoint: endpoint, metadataPolicy: .authenticatedOnly,
            headerOverrides: .init(), consent: .approved(.init(UUID())), deadline: deadline)
    }

    func plan(selecting selected: ProviderConfiguration? = nil) -> AnisetteRemoteAcquisition.Plan {
        .init(status: status, selected: selected ?? route, alternatives: [alternate], rotationDisabled: false)
    }

    func flow(peer: Peer, current: AnisetteRemoteAcquisition.Current? = nil) -> AnisetteRemoteAcquisition {
        let adapter = RemoteAnisetteAdapter(clock: clock, authorize: { _, _ in await peer.authority(self.generations) },
            readState: { request in request == self.next ? self.retained : nil },
            exchange: { try await peer.exchange($0, $1, retained: $2 != nil) })
        return AnisetteRemoteAcquisition(scope: scope, clock: clock, current: current ?? { _ in self.plan() },
            readHeaders: { try await adapter.headers(for: $0, using: $1, expectedGenerations: $2) },
            reconcile: { try await peer.reconcile($0, $1, $2) })
    }
}

private actor Peer {
    enum Result: Sendable, Equatable {
        case success, denied, malformed, expired, cancelled, stale, unresolved
    }

    struct Read: Sendable, Equatable {
        let operation: OperationIdentity
        let endpoint: ProviderEndpoint
        let retained: Bool
    }

    static let resource = UUID()
    private let result: Result
    private(set) var reads: [Read] = []
    private(set) var recovered: [OperationIdentity] = []

    init(_ result: Result = .success) { self.result = result }

    func authority(_ current: ContextGenerations) -> ContextGenerations {
        if result == .stale && !reads.isEmpty { return ContextGenerations() }
        return current
    }

    func exchange(_ request: AnisetteRequest, _ route: ProviderConfiguration, retained: Bool) throws -> AnisetteHeaders {
        reads.append(.init(operation: request.operation, endpoint: route.endpoint, retained: retained))
        switch result {
        case .success, .malformed, .stale: break
        case .denied: throw failure(.userRejected, request)
        case .expired: throw failure(.deadlineExceeded, request)
        case .cancelled:
            withUnsafeCurrentTask { $0?.cancel() }
        case .unresolved:
            throw ProviderCleanupRecoveryFailure(primaryFailure: failure(.userRejected, request),
                cleanupFailure: failure(.unknownOutcome, request), recoveryResourceID: Self.resource)
        }
        let otp = try ProviderHeaderValue(rawValue: Cell.privateValue + "-\(reads.count)")
        let machine = try ProviderHeaderValue(rawValue: Cell.privateValue)
        let entries: [AnisetteHeaders.Entry] = result == .malformed ? [.init(key: .machineID, value: machine)] : [
            .init(key: .oneTimePassword, value: otp), .init(key: .machineID, value: machine)
        ]
        return try AnisetteHeaders(entries: entries)
    }

    func reconcile(_ request: AnisetteRequest, _ route: ProviderConfiguration, _ resource: UUID?) throws {
        guard resource == Self.resource, let read = reads.first,
              read.operation == request.operation, read.endpoint == route.endpoint else {
            throw failure(.staleGeneration, request)
        }
        recovered.append(request.operation)
    }

    private func failure(_ code: FailureCode, _ request: AnisetteRequest) -> Failure {
        Failure(classification: .init(domain: .transport, code: code, phase: .acquiring, retry: .newAttempt,
            effectCertainty: code == .unknownOutcome ? .unknown : .unavailable, recoveryAction: .none),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID,
            scope: try? request.scope.protectedStorageScope())
    }
}
