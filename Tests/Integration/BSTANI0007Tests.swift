import ByStoreAnisetteRemote
import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTANI0007Tests: XCTestCase {
    func testRemoteLeaseBelongsToTheExactExchangeAndReleasesOnce() async throws {
        let f = try Fixture()
        let owner = Owner(f.plan())
        let peer = Peer([.reply(.fields(try f.fields()))])
        let flow = f.flow(owner: owner, peer: peer)
        let lease = try await flow.acquire(f.request, matching: f.status)
        try lease.validate(request: f.request, currentScope: f.request.scope, at: f.clock.now())
        XCTAssertEqual(lease.headers.value(for: .oneTimePassword)?.rawValue, "private-fixture-otp")
        XCTAssertFalse(String(reflecting: lease).contains("private-fixture"))
        await expect(.unavailable, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        let otherLease = try AnisetteLease(request: f.request, headers: lease.headers, acquiredAt: f.clock.now())
        await expect(.staleGeneration, f) { try await flow.release(otherLease) }
        try await flow.release(lease)
        try await flow.release(lease)
        await expect(.staleGeneration, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [.init(f.primary, .legacy)])
    }

    func testRotationPreservesTheCurrentProviderAndSelection() async throws {
        let f = try Fixture()
        let plan = f.plan()
        let owner = Owner(plan)
        let peer = Peer([.failure(.transportFailure), .reply(.fields(try f.fields()))])
        let flow = f.flow(owner: owner, peer: peer)
        let lease = try await flow.acquire(f.request, matching: f.status)
        XCTAssertEqual(lease.scope, f.request.scope)
        try await flow.release(lease)
        await assertReads(peer, [.init(f.primary, .legacy), .init(f.second, .legacy)])
        let saved = await owner.current()
        XCTAssertEqual(saved, plan)
    }

    func testAllServersFailAndRotationDisabledUsesOnlyTheSelectedOperator() async throws {
        let f = try Fixture()
        for disabled in [false, true] {
            let owner = Owner(f.plan(disabled: disabled))
            let peer = Peer([.failure(.transportFailure), .failure(.backendFailure)])
            let flow = f.flow(owner: owner, peer: peer)
            await expect(disabled ? .transportFailure : .backendFailure, f) {
                _ = try await flow.acquire(f.request, matching: f.status)
            }
            await assertReads(peer, disabled ? [.init(f.primary, .legacy)] : [.init(f.primary, .legacy), .init(f.second, .legacy)])
        }
    }

    func testForeignProviderStaleGenerationAndNonRemoteRoutesCannotDispatch() async throws {
        let f = try Fixture()
        let scope = f.request.scope
        let foreign = ProviderScope(installationID: scope.installationID, owner: scope.owner,
            revision: ProviderRevision(providerID: ProviderID("private-other-operator"),
                configurationRevision: scope.revision.configurationRevision, generation: scope.revision.generation))
        let stale = ProviderScope(installationID: scope.installationID, owner: scope.owner,
            revision: ProviderRevision(providerID: scope.providerID,
                configurationRevision: scope.revision.configurationRevision, generation: .init(rawValue: 4)))
        let foreignOwner = ProviderScope(installationID: scope.installationID, owner: .account(AccountID(Fixture.id(88))),
                                        revision: scope.revision)
        for different in [foreign, stale, foreignOwner] {
            let route = try f.route(2, scope: different)
            let owner = Owner(f.plan(alternatives: [route]))
            let peer = Peer([])
            await expect(.staleGeneration, f) {
                _ = try await f.flow(owner: owner, peer: peer).acquire(f.request, matching: f.status)
            }
            await assertReads(peer, [])
        }
        let local = try f.route(2, mode: .local)
        let peer = Peer([])
        await expect(.unavailable, f) {
            _ = try await f.flow(owner: Owner(f.plan(alternatives: [local])), peer: peer).acquire(f.request, matching: f.status)
        }
        await assertReads(peer, [])
    }

    func testDuplicateConsentsAndUnboundedRoutesAreRejectedBeforeDispatch() async throws {
        let f = try Fixture()
        let sameGrant = try f.route(2, consent: f.primary.consent)
        let conflicting: [[ProviderConfiguration]] = [
            [f.primary], [sameGrant],
            Array(repeating: f.second, count: ProviderRegistrySnapshot.maximumEntries)
        ]
        for alternatives in conflicting {
            let peer = Peer([])
            let flow = f.flow(owner: Owner(f.plan(alternatives: alternatives)), peer: peer)
            await expect(.invalidInput, f) { _ = try await flow.acquire(f.request, matching: f.status) }
            await assertReads(peer, [])
        }
        let maximum = try (2...ProviderRegistrySnapshot.maximumEntries).map { try f.route($0) }
        let peer = Peer([.reply(.fields(try f.fields()))])
        let flow = f.flow(owner: Owner(f.plan(alternatives: maximum)), peer: peer)
        let lease = try await flow.acquire(f.request, matching: f.status)
        try await flow.release(lease)
        await assertReads(peer, [.init(f.primary, .legacy)])
    }

    func testDeniedConsentAndMalformedReplyAreTerminal() async throws {
        let f = try Fixture()
        let missing = [try XCTUnwrap(f.fields().first)]
        for (reply, code) in [(RemoteHeaderReply.rejected, FailureCode.userRejected), (.fields(missing), .invalidInput)] {
            let peer = Peer([.reply(reply), .reply(.fields(try f.fields()))])
            let flow = f.flow(owner: Owner(f.plan()), peer: peer)
            await expect(code, f) { _ = try await flow.acquire(f.request, matching: f.status) }
            await assertReads(peer, [.init(f.primary, .legacy)])
        }
        let owner = Owner(f.plan())
        await owner.withdraw(f.primary)
        let peer = Peer([])
        let flow = f.flow(owner: owner, peer: peer)
        await expect(.userRejected, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [])
    }

    func testCancelledOrExpiredRequestStopsBeforeAndAfterReading() async throws {
        let f = try Fixture()
        let owner = Owner(f.plan())
        let idlePeer = Peer([])
        let idleFlow = f.flow(owner: owner, peer: idlePeer)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await idleFlow.acquire(f.request, matching: f.status)
        }
        await expect(.cancelled, f) { _ = try await cancelled.value }
        await assertReads(idlePeer, [])

        let cancelledPeer = Peer([.reply(.fields(try f.fields()))]) {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let activeFlow = f.flow(owner: owner, peer: cancelledPeer)
        let cancelledRead = Task { try await activeFlow.acquire(f.request, matching: f.status) }
        await expect(.cancelled, f) { _ = try await cancelledRead.value }
        await assertReads(cancelledPeer, [.init(f.primary, .legacy)])

        let expiredPeer = Peer([.reply(.fields(try f.fields()))]) {
            f.clock.advance(to: f.request.deadline.instant)
        }
        let expiredFlow = f.flow(owner: owner, peer: expiredPeer)
        await expect(.deadlineExceeded, f) { _ = try await expiredFlow.acquire(f.request, matching: f.status) }
        await assertReads(expiredPeer, [.init(f.primary, .legacy)])
        await expect(.deadlineExceeded, f) { _ = try await idleFlow.acquire(f.request, matching: f.status) }
        await assertReads(idlePeer, [])
    }

    func testChangedOwnerPlanAfterReplyPreventsLeasePublication() async throws {
        let f = try Fixture()
        let owner = Owner(f.plan())
        let peer = Peer([.reply(.fields(try f.fields()))]) { await owner.change(f.plan(disabled: true)) }
        let flow = f.flow(owner: owner, peer: peer)
        await expect(.staleGeneration, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [.init(f.primary, .legacy)])
    }

    func testUnknownOutcomeRetainsExactOriginalAndNeverRotatesOrReplays() async throws {
        let f = try Fixture()
        let reconciliation = RecoveryProbe()
        let peer = Peer([.failure(.unknownOutcome), .reply(.fields(try f.fields()))])
        let flow = f.flow(owner: Owner(f.plan()), peer: peer, reconcile: { try await reconciliation.run($0, $1, $2) })
        do {
            _ = try await flow.acquire(f.request, matching: f.status)
            XCTFail("Expected reconciliation")
        } catch let problem as ProviderAcquisitionRecoveryFailure {
            XCTAssertEqual(problem.operationID, f.request.operation.operationID)
            XCTAssertEqual(problem.attemptID, f.request.operation.attemptID)
            XCTAssertEqual(problem.primaryFailure.effectCertainty, .unknown)
            XCTAssertFalse(String(reflecting: problem).contains("private-fixture"))
        }
        let foreign = try f.makeRequest(9)
        await expect(.staleGeneration, f, request: foreign) { try await flow.reconcileAcquisition(foreign) }
        await expect(.unavailable, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await expect(.unknownOutcome, f) { try await flow.reconcileAcquisition(f.request) }
        await expect(.unavailable, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        try await flow.reconcileAcquisition(f.request)
        let effects = await reconciliation.calls
        XCTAssertEqual(effects, [.init(f.request, f.primary, nil), .init(f.request, f.primary, nil)])
        await assertReads(peer, [.init(f.primary, .legacy)])
        let next = try await flow.acquire(foreign, matching: f.status)
        try await flow.release(next)
        await assertReads(peer, [.init(f.primary, .legacy), .init(f.primary, .legacy)])
    }

    func testCleanupFailureRetainsTheOriginalRecoveryResource() async throws {
        let f = try Fixture()
        let owner = Owner(f.plan())
        let recovery = RecoveryProbe(failFirst: false)
        let resource = Fixture.id(91)
        let flow = AnisetteRemoteAcquisition(scope: f.request.scope, clock: f.clock,
            current: { _ in await owner.current() },
            readHeaders: { request, _, _ in
                throw ProviderCleanupRecoveryFailure(primaryFailure: transportFailure(.invalidInput, request),
                    cleanupFailure: transportFailure(.unknownOutcome, request), recoveryResourceID: resource)
            }, reconcile: { try await recovery.run($0, $1, $2) })
        do {
            _ = try await flow.acquire(f.request, matching: f.status)
            XCTFail("Expected cleanup recovery")
        } catch let problem as ProviderCleanupRecoveryFailure {
            XCTAssertEqual(problem.primaryFailure.code, .invalidInput)
            XCTAssertEqual(problem.cleanupFailure.effectCertainty, .unknown)
            XCTAssertEqual(problem.recoveryResourceID, resource)
        }
        try await flow.reconcileAcquisition(f.request)
        let effects = await recovery.calls
        XCTAssertEqual(effects, [.init(f.request, f.primary, resource)])
    }

    func testProtectedV3InputUsesExactScopeAndLegacyFallbackStaysOnTheSameRoute() async throws {
        let f = try Fixture()
        let state = try f.state(ready: true)
        let owner = Owner(f.plan())
        let peer = Peer([.reply(.unsupportedVersion), .reply(.fields(try f.fields()))])
        let flow = f.flow(owner: owner, peer: peer, readState: { _ in state }, usingFixtureState: true)
        let lease = try await flow.acquire(f.request, matching: f.status)
        XCTAssertEqual(lease.scope, state.scope)
        XCTAssertFalse(String(reflecting: state).contains(state.stateID.rawValue.uuidString))
        try await flow.release(lease)
        await assertReads(peer, [.init(f.primary, .state), .init(f.primary, .legacy)])

        let mismatch = try f.state(ready: true, generations: ContextGenerations(account: .init(rawValue: 9)))
        let rejection = Peer([])
        let rejectFlow = f.flow(owner: owner, peer: rejection, readState: { _ in mismatch }, usingFixtureState: true)
        await expect(.staleGeneration, f) { _ = try await rejectFlow.acquire(f.request, matching: f.status) }
        await assertReads(rejection, [])
    }

    func testStorageReadFailureCannotBecomeAnUnknownRemoteEffect() async throws {
        let f = try Fixture()
        let peer = Peer([])
        let flow = f.flow(owner: Owner(f.plan()), peer: peer, readState: { _ in throw FixtureError.unavailable })
        await expect(.persistenceFailure, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await expect(.persistenceFailure, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [])
    }

    func testAdapterRedactsUntypedExchangeFailureAndPreservesUncertainty() async throws {
        let f = try Fixture()
        let owner = Owner(f.plan())
        let adapter = RemoteAnisetteAdapter(clock: f.clock, authorize: { try await owner.authorize($0, $1) },
            readState: { _ in nil }, exchange: { _, _, _ in throw PrivateExchangeError() })
        do {
            _ = try await adapter.headers(for: f.request, using: f.primary, expectedGenerations: f.generations)
            XCTFail("Expected typed redacted failure")
        } catch let error as Failure {
            XCTAssertEqual(error.code, .unknownOutcome)
            XCTAssertEqual(error.effectCertainty, .unknown)
            XCTAssertEqual(error.operationID, f.request.operation.operationID)
            XCTAssertFalse(String(describing: error).contains("private-fixture-exchange"))
            XCTAssertFalse(String(reflecting: error).contains("private-fixture-exchange"))
        } catch {
            XCTFail("Expected typed redacted failure")
        }
    }

    func testStateRevisionChangeDuringReadPreventsLease() async throws {
        let f = try Fixture()
        let prior = try f.state(ready: false)
        let updated = try ProviderStateSnapshot(stateID: prior.stateID, scope: prior.scope, revision: .init(rawValue: 2),
            provisioningStatus: .unprovisioned, adiIdentifierReference: nil, adiBlobReference: nil,
            libraryManifestDigest: nil, protectedGenerations: prior.protectedGenerations)
        let state = StateProbe(prior)
        let peer = Peer([.reply(.fields(try f.fields()))]) { await state.change(updated) }
        let flow = f.flow(owner: Owner(f.plan()), peer: peer, readState: { _ in await state.current() })
        await expect(.staleGeneration, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [.init(f.primary, .legacy)])
    }

    func testConsentWithdrawalWhileAwaitingResponseStopsBeforeLease() async throws {
        let f = try Fixture()
        let owner = Owner(f.plan())
        let peer = Peer([.reply(.fields(try f.fields()))]) { await owner.withdraw(f.primary) }
        let flow = f.flow(owner: owner, peer: peer)
        await expect(.userRejected, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [.init(f.primary, .legacy)])
    }

    func testTransportAdmissionCannotSubstituteTheOwnerPlanGenerations() async throws {
        let f = try Fixture()
        let owner = Owner(f.plan())
        let peer = Peer([.reply(.fields(try f.fields()))])
        let adapter = RemoteAnisetteAdapter(clock: f.clock,
            authorize: { _, _ in ContextGenerations(account: .init(rawValue: 6), session: .init(rawValue: 9)) },
            readState: { _ in nil }, exchange: f.exchange(peer))
        let flow = AnisetteRemoteAcquisition(scope: f.request.scope, clock: f.clock, current: { _ in await owner.current() },
            readHeaders: { try await adapter.headers(for: $0, using: $1, expectedGenerations: $2) },
            reconcile: { _, _, _ in throw FixtureError.unavailable })
        await expect(.staleGeneration, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [])
    }

    func testExactRegistryEndpointIsRequiredForTheSelectedRoute() async throws {
        let f = try Fixture()
        let supplied = AnisetteRemoteAcquisition.Plan(status: f.status, selected: f.second,
            alternatives: [f.primary], rotationDisabled: false)
        let peer = Peer([])
        let flow = f.flow(owner: Owner(supplied), peer: peer)
        await expect(.staleGeneration, f) { _ = try await flow.acquire(f.request, matching: f.status) }
        await assertReads(peer, [])
    }

    func testFailedAcquisitionPreservesM17LastGoodAcrossReopen() async throws {
        let f = try Fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-m17-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: Fixture.id(93)),
            version: PrivateStore.providerResetWriterSchemaVersion, minimumReadableVersion: 1)
        let owner = Owner(f.plan())
        let state = try f.state(ready: false)
        do {
            let store = PrivateStore(rootURL: root, installationID: state.scope.installationID,
                                     clock: f.clock, writerAuthorized: true)
            guard case .ready = try await store.open(schema) else { throw FixtureError.unavailable }
            do {
                let repository = AnisetteRepository(store: store, schema: schema, clock: f.clock, vault: EmptyVault())
                let operation = try f.makeRequest(12).operation
                let mutation = try await repository.prepare(state, replacing: nil, operation: operation, deadline: f.request.deadline)
                let receipt = try await repository.submit(mutation)
                XCTAssertEqual(receipt.disposition, .committed)
                let peer = Peer([.failure(.transportFailure), .failure(.transportFailure)])
                let adapter = RemoteAnisetteAdapter(clock: f.clock, repository: repository,
                    authorize: { try await owner.authorize($0, $1) }, exchange: f.exchange(peer))
                let flow = AnisetteRemoteAcquisition(scope: f.request.scope, clock: f.clock,
                    current: { _ in await owner.current() },
                    readHeaders: { try await adapter.headers(for: $0, using: $1, expectedGenerations: $2) },
                    reconcile: { _, _, _ in throw FixtureError.unavailable })
                await expect(.transportFailure, f) { _ = try await flow.acquire(f.request, matching: f.status) }
                await assertReads(peer, [.init(f.primary, .legacy), .init(f.second, .legacy)])
                try await store.close()
            } catch {
                try? await store.close()
                throw error
            }
            let reopened = PrivateStore(rootURL: root, installationID: state.scope.installationID,
                                        clock: f.clock, writerAuthorized: true)
            guard case .ready = try await reopened.open(schema) else { throw FixtureError.unavailable }
            do {
                let repository = AnisetteRepository(store: reopened, schema: schema, clock: f.clock, vault: EmptyVault())
                let read = try await repository.read(state.scope, operation: f.request.operation, deadline: f.request.deadline)
                guard case .retained(let current) = read else { throw FixtureError.unavailable }
                XCTAssertEqual(current, state)
                try await reopened.close()
            } catch {
                try? await reopened.close()
                throw error
            }
            try FileManager.default.removeItem(at: root)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func expect(_ code: FailureCode, _ fixture: Fixture, request: AnisetteRequest? = nil,
                        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed rejection", file: file, line: line)
        } catch let error as Failure {
            XCTAssertEqual(error.code, code, file: file, line: line)
            if let operation = error.operationID {
                XCTAssertEqual(operation, (request ?? fixture.request).operation.operationID, file: file, line: line)
            }
            for text in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(text.contains("private-fixture"), file: file, line: line)
            }
        } catch {
            XCTFail("Expected redacted Failure", file: file, line: line)
        }
    }

    private func assertReads(_ peer: Peer, _ expected: [Peer.Read], file: StaticString = #filePath, line: UInt = #line) async {
        let actual = await peer.reads
        XCTAssertEqual(actual, expected, file: file, line: line)
    }
}

private struct Fixture: Sendable {
    let clock = Clock()
    let request: AnisetteRequest
    let primary: ProviderConfiguration
    let second: ProviderConfiguration
    let status: ProviderRuntimeStatus
    let generations = ContextGenerations(account: .init(rawValue: 5), session: .init(rawValue: 8))

    init() throws {
        let installation = InstallationID(Fixture.id(1))
        let scope = ProviderScope(installationID: installation, owner: .account(AccountID(Fixture.id(2))),
            revision: ProviderRevision(providerID: ProviderID("private-fixture-provider"), configurationRevision: .init(rawValue: 2),
                                       generation: .init(rawValue: 3)))
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
        request = try AnisetteRequest(operation: Self.operation(1), scope: scope,
                                      purpose: AnisettePurpose(rawValue: "remote-exchange"), deadline: deadline)
        primary = try Self.route(1, scope: scope, deadline: deadline, mode: .remote)
        second = try Self.route(2, scope: scope, deadline: deadline, mode: .remote)
        status = try ProviderRuntimeStatus(scope: scope, revision: .init(rawValue: 8), generations: generations,
            selection: .remote(rowID: Self.id(7), providerID: scope.providerID), availability: .available,
            localCapability: .unknown, endpointDigest: ProviderRegistryEndpoint(primary.endpoint.url.absoluteString).digest,
            registryID: ConfigSnapshotID(scope: Scope(installationID: installation), schemaVersion: 1, revision: .init(rawValue: 4)),
            requiresDrain: true)
    }

    func plan(disabled: Bool = false, alternatives: [ProviderConfiguration]? = nil) -> AnisetteRemoteAcquisition.Plan {
        .init(status: status, selected: primary, alternatives: alternatives ?? [second], rotationDisabled: disabled)
    }

    func makeRequest(_ value: Int) throws -> AnisetteRequest {
        try AnisetteRequest(operation: Self.operation(value), scope: request.scope, purpose: request.purpose, deadline: request.deadline)
    }

    func route(_ number: Int, scope: ProviderScope? = nil, mode: AnisetteProviderMode = .remote,
               consent: ProviderConsent? = nil) throws -> ProviderConfiguration {
        try Self.route(number, scope: scope ?? request.scope, deadline: request.deadline, mode: mode, consent: consent)
    }

    static func route(_ number: Int, scope: ProviderScope, deadline: MonotonicDeadline,
                      mode: AnisetteProviderMode, consent: ProviderConsent? = nil) throws -> ProviderConfiguration {
        let url = try XCTUnwrap(URL(string: "https://private-fixture.invalid/remote/\(number)"))
        return try ProviderConfiguration(scope: scope, mode: mode, endpoint: ProviderEndpoint(url: url),
            metadataPolicy: .authenticatedOnly, headerOverrides: ProviderHeaderOverrides(),
            consent: consent ?? .approved(DecisionID(id(number + 3_000))), deadline: deadline)
    }

    func fields() throws -> [AnisetteHeaders.Entry] {
        try [.init(key: .machineID, value: ProviderHeaderValue(rawValue: "private-fixture-mid")),
             .init(key: .oneTimePassword, value: ProviderHeaderValue(rawValue: "private-fixture-otp"))]
    }

    func state(ready: Bool, generations: ContextGenerations? = nil) throws -> ProviderStateSnapshot {
        let scope = request.scope
        let generations = generations ?? self.generations
        let identity = try scope.protectedStorageScope()
        let reference: (Int) -> SecretRef = { index in
            SecretRef(id: Self.id(index), owner: .anisette, purpose: .providerState, scope: identity,
                      generations: generations, protectionClass: .providerState)
        }
        return try ProviderStateSnapshot(stateID: ProviderStateID(rawValue: Self.id(81)), scope: scope, revision: .init(rawValue: 1),
            provisioningStatus: ready ? .ready : .unprovisioned, adiIdentifierReference: ready ? reference(82) : nil,
            adiBlobReference: ready ? reference(83) : nil, libraryManifestDigest: nil, protectedGenerations: generations)
    }

    func exchange(_ peer: Peer, usingFixtureState: Bool = false) -> RemoteAnisetteAdapter.Exchange {
        { request, configuration, state in
            let client = RemoteAnisetteClient(transport: peer, clock: clock, currentConfiguration: { _ in configuration })
            let query: RemoteHeaderQuery
            if usingFixtureState {
                guard let state, state.scope == request.scope, state.adiIdentifierReference?.id == Self.id(82),
                      state.usableADIReference?.id == Self.id(83) else { throw FixtureError.unavailable }
                query = .providerState(scope: state.scope, identifier: Data(repeating: 3, count: 16),
                                       state: Data("opaque-private-fixture-state".utf8))
            } else {
                guard state == nil else { throw FixtureError.unavailable }
                query = .legacy
            }
            return try await client.headers(for: request, using: configuration, query: query)
        }
    }

    func flow(owner: Owner, peer: Peer, readState: @escaping RemoteAnisetteAdapter.ReadState = { _ in nil },
              usingFixtureState: Bool = false,
              reconcile: @escaping AnisetteRemoteAcquisition.Reconcile = { _, _, _ in throw FixtureError.unavailable }) -> AnisetteRemoteAcquisition {
        let adapter = RemoteAnisetteAdapter(clock: clock, authorize: { try await owner.authorize($0, $1) }, readState: readState,
            exchange: exchange(peer, usingFixtureState: usingFixtureState))
        return AnisetteRemoteAcquisition(scope: request.scope, clock: clock, current: { _ in await owner.current() },
            readHeaders: { try await adapter.headers(for: $0, using: $1, expectedGenerations: $2) }, reconcile: reconcile)
    }

    static func id(_ value: Int) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, UInt8(value >> 8), UInt8(truncatingIfNeeded: value)))
    }

    private static func operation(_ value: Int) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(id(value+100)), attemptID: AttemptID(id(value+200)),
                          requestID: RequestID(id(value+300)))
    }
}

private final class Clock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time = MonotonicInstant(uptimeNanoseconds: 1)
    func now() -> MonotonicInstant { lock.withLock { time } }
    func advance(to next: MonotonicInstant) { lock.withLock { time = next } }
}

private actor Owner {
    private var plan: AnisetteRemoteAcquisition.Plan
    private var withdrawn: Set<ProviderEndpoint> = []

    init(_ plan: AnisetteRemoteAcquisition.Plan) { self.plan = plan }
    func current() -> AnisetteRemoteAcquisition.Plan { plan }
    func change(_ next: AnisetteRemoteAcquisition.Plan) { plan = next }
    func withdraw(_ configuration: ProviderConfiguration) { withdrawn.insert(configuration.endpoint) }

    func authorize(_ request: AnisetteRequest, _ configuration: ProviderConfiguration) throws -> ContextGenerations {
        let routes = plan.rotationDisabled ? [plan.selected] : [plan.selected] + plan.alternatives
        guard request.scope == plan.status.scope, routes.contains(configuration),
              !withdrawn.contains(configuration.endpoint) else { throw transportFailure(.userRejected, request) }
        return plan.status.generations
    }
}

private actor Peer: RemoteAnisetteTransport {
    enum Reply: Sendable { case reply(RemoteHeaderReply), failure(FailureCode) }
    enum Route: Equatable, Sendable { case legacy, state }
    struct Read: Equatable, Sendable {
        let endpoint: ProviderEndpoint
        let route: Route
        init(_ configuration: ProviderConfiguration, _ route: Route) { self.init(configuration.endpoint, route) }
        init(_ endpoint: ProviderEndpoint, _ route: Route) {
            self.endpoint = endpoint
            self.route = route
        }
    }

    private var scripted: [Reply]
    private let onRead: @Sendable () async -> Void
    private(set) var reads: [Read] = []
    init(_ scripted: [Reply], onRead: @escaping @Sendable () async -> Void = {}) {
        self.scripted = scripted
        self.onRead = onRead
    }

    func readHeaders(_ query: RemoteHeaderQuery, endpoint: ProviderEndpoint,
                     request: AnisetteRequest, deadline: MonotonicDeadline) async throws -> RemoteHeaderReply {
        switch query {
        case .legacy: reads.append(Read(endpoint, .legacy))
        case .providerState(let scope, let identifier, let data):
            guard scope == request.scope, identifier.count == 16,
                  data == Data("opaque-private-fixture-state".utf8) else { throw FixtureError.unavailable }
            reads.append(Read(endpoint, .state))
        }
        guard !scripted.isEmpty else { throw FixtureError.unavailable }
        let response = scripted.removeFirst()
        await onRead()
        switch response {
        case .reply(let reply): return reply
        case .failure(let code): throw transportFailure(code, request)
        }
    }

    func openProvisioning(endpoint: ProviderEndpoint, request: AnisetteRequest,
                          deadline: MonotonicDeadline) async throws -> any RemoteProvisioningConnection {
        throw FixtureError.unavailable
    }
}

private actor RecoveryProbe {
    struct Call: Equatable, Sendable {
        let request: AnisetteRequest
        let route: ProviderConfiguration
        let resource: UUID?
        init(_ request: AnisetteRequest, _ route: ProviderConfiguration, _ resource: UUID?) {
            self.request = request
            self.route = route
            self.resource = resource
        }
    }
    private var failFirst: Bool
    private(set) var calls: [Call] = []
    init(failFirst: Bool = true) { self.failFirst = failFirst }
    func run(_ request: AnisetteRequest, _ route: ProviderConfiguration, _ resource: UUID?) throws {
        calls.append(.init(request, route, resource))
        if failFirst {
            failFirst = false
            throw transportFailure(.unknownOutcome, request)
        }
    }
}

private actor StateProbe {
    private var state: ProviderStateSnapshot
    init(_ state: ProviderStateSnapshot) { self.state = state }
    func current() -> ProviderStateSnapshot { state }
    func change(_ updated: ProviderStateSnapshot) { state = updated }
}

private struct EmptyVault: ProviderVaultMetadataReading {
    func recoveryMetadataInventoryPage(partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
                                       afterAccount: String?, limit: Int) async throws -> ScopedVaultRecoveryMetadataPage {
        throw FixtureError.unavailable
    }
}

private struct PrivateExchangeError: Error, CustomStringConvertible {
    var description: String { "private-fixture-exchange" }
}

private enum FixtureError: Error { case unavailable }

private func transportFailure(_ code: FailureCode, _ request: AnisetteRequest) -> Failure {
    let uncertain = code == .unknownOutcome
    return Failure(classification: FailureClassification(domain: .transport, code: code, phase: .acquiring,
        retry: uncertain ? .afterReconciliation : .safeRead, effectCertainty: uncertain ? .unknown : .unavailable,
        recoveryAction: uncertain ? .reconcileEffect : .none),
        operationID: request.operation.operationID, attemptID: request.operation.attemptID,
        scope: try? request.scope.protectedStorageScope())
}
