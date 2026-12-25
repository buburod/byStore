import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTDEV0016Tests: XCTestCase, @unchecked Sendable {
    func testBrowseUsesOnlyDeclaredTypesAndDenialStartsNothing() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let undeclared = try BonjourServiceType("_other._tcp")
        await expect(.invalidInput, context) {
            _ = try await f.workflow.browse(.services([undeclared]), context: context)
        }
        await f.authority.setAccess(.denied)
        await expect(.userRejected, context) {
            _ = try await f.workflow.browse(.services([f.printing]), context: context)
        }
        await f.authority.setAccess(.unavailable)
        await expect(.unavailable, context) {
            _ = try await f.workflow.browse(.services([f.printing]), context: context)
        }
        XCTAssertEqual(f.transport.startCount, 0)
        await f.authority.setAccess(.available)
        let stream = try await f.workflow.browse(.services([f.printing]), context: context)
        XCTAssertEqual(f.transport.current?.types, [f.printing])
        f.transport.yield(1, services: [f.service("private-printer", type: f.printing, port: 631)])
        f.transport.finish()
        var iterator = stream.makeAsyncIterator()
        let received = try await iterator.next()
        XCTAssertEqual(received?.services.map(\.endpoint.port), [631])
        let end = try await iterator.next()
        XCTAssertNil(end)
        let stops = await f.drain.requests
        XCTAssertEqual(stops.count, 1)
    }

    func testScopedRefreshReplacesPortAndRemovalsAndIgnoresOldSequence() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
        XCTAssertEqual(f.transport.current?.types, Set(f.remoteTypes))
        var iterator = stream.makeAsyncIterator()
        f.transport.yield(1, services: [f.service("private-b", port: 551), f.service("private-a", port: 550)])
        let initialValue = try await iterator.next()
        let initial = try XCTUnwrap(initialValue)
        XCTAssertEqual(initial.services.map(\.instance), ["private-a", "private-b"])
        let first = try XCTUnwrap(initial.services.first)
        let second = try XCTUnwrap(initial.services.last)
        try await f.workflow.validate(first, in: context)
        f.clock.move(20)
        f.transport.yield(2, services: [f.service("private-a", port: 552, observed: 20), f.service("private-b", port: 551)])
        let updateValue = try await iterator.next()
        let update = try XCTUnwrap(updateValue)
        XCTAssertEqual(update.services.map(\.endpoint.port), [552, 551])
        XCTAssertNotEqual(update.services.first?.id, first.id)
        XCTAssertEqual(update.services.last?.id, second.id)
        await expect(.staleGeneration, context) { try await f.workflow.validate(first, in: context) }
        let current = try XCTUnwrap(update.services.first)
        try await f.workflow.validate(current, in: context)
        f.transport.yield(1, services: [f.service("private-a", port: 550)])
        f.transport.yield(3, services: [])
        let removed = try await iterator.next()
        XCTAssertEqual(removed?.sequence, 3)
        XCTAssertEqual(removed?.services.count, 0)
        await expect(.staleGeneration, context) { try await f.workflow.validate(current, in: context) }
        f.transport.finish()
        _ = try await iterator.next()
    }

    func testRejectsOlderResolutionEvenInLaterFrame() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        f.clock.move(20)
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
        var iterator = stream.makeAsyncIterator()
        f.transport.yield(1, services: [f.service("private-peer", port: 551, observed: 20)])
        let value = try await iterator.next()
        XCTAssertEqual(value?.services.first?.endpoint.port, 551)
        f.transport.yield(2, services: [f.service("private-peer", port: 550, observed: 10)])
        f.transport.finish()
        await expect(.staleGeneration, context) { _ = try await iterator.next() }
    }

    func testRemovedServiceCannotReturnThroughItsOldResolution() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
        var iterator = stream.makeAsyncIterator()
        let retired = f.service("private-peer", port: 550)
        f.transport.yield(1, services: [retired])
        let first = try await iterator.next()
        f.transport.yield(2, services: [])
        _ = try await iterator.next()

        f.clock.move(20)
        let recovered = f.service("private-peer", port: 551, observed: 20)
        f.transport.yield(3, services: [recovered])
        let current = try await iterator.next()
        XCTAssertNotEqual(current?.services.first?.id, first?.services.first?.id)
        f.transport.yield(4, services: [])
        _ = try await iterator.next()
        f.transport.yield(5, services: [recovered])
        f.transport.finish()
        await expect(.staleGeneration, context) { _ = try await iterator.next() }
    }

    func testSideJITTargetsHTTPAndPrefersExactName() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let stream = try await f.workflow.browse(.sideJIT, context: context)
        XCTAssertEqual(f.transport.current?.types, [f.http])
        f.transport.yield(1, services: [f.service("my-SideJITServer", type: f.http, port: 8081),
            f.service("Other HTTP", type: f.http, port: 80), f.service("sidejitserver", type: f.http, port: 8080)])
        f.transport.finish()
        var iterator = stream.makeAsyncIterator()
        let result = try await iterator.next()
        XCTAssertEqual(result?.services.count, 2)
        XCTAssertEqual(result?.preferredSideJITService?.instance, "sidejitserver")
        XCTAssertEqual(result?.preferredSideJITService?.endpoint.port, 8080)
        _ = try await iterator.next()
    }

    func testDeviceDiscoveryProjectsLocalProtocolCandidatesWithoutConvertingHTTP() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let remoteOnly = try DiscoveryRequest(context: context, protocols: [.remotePairing], routeKinds: [.remote])
        await expect(.unavailable, context) { _ = try await f.workflow.discover(remoteOnly) }
        XCTAssertEqual(f.transport.startCount, 0)
        let request = try DiscoveryRequest(context: context, protocols: [.lockdown, .remotePairing], routeKinds: [.localNetwork])
        let stream = try await f.workflow.discover(request)
        XCTAssertEqual(f.transport.current?.types, Set(f.remoteTypes + [f.lockdown]))
        f.transport.yield(1, services: [f.service("private-lockdown", type: f.lockdown, port: 62078),
                                        f.service("private-rp", port: 49234)])
        f.transport.finish()
        var candidates: [DeviceCandidate] = []
        for try await candidate in stream { candidates.append(candidate) }
        XCTAssertEqual(candidates.map(\.route), [.localNetwork, .localNetwork])
        XCTAssertEqual(candidates.map(\.protocols), [[.lockdown], [.remotePairing]])
        XCTAssertEqual(candidates.map(\.endpoint.port), [62078, 49234])
        XCTAssertTrue(candidates.allSatisfy { !String(reflecting: $0).contains("private-") })
    }

    func testFiniteDiscoveryOffersOnlyCurrentPortsAndRechecksExactCandidate() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let request = try DiscoveryRequest(context: context, protocols: [.remotePairing], routeKinds: [.localNetwork],
                                           maximumCandidates: 1)
        let stream = try await f.workflow.discover(request)
        f.transport.yield(1, services: [f.service("private-peer", port: 550, observed: 9)])
        f.transport.yield(2, services: [f.service("private-peer", port: 551)])
        f.transport.finish()
        var candidates: [DeviceCandidate] = []
        for try await candidate in stream { candidates.append(candidate) }
        XCTAssertEqual(candidates.map(\.endpoint.port), [551])
        let current = try XCTUnwrap(candidates.first)
        try await f.workflow.validate(current, in: context)
        let obsolete = try DeviceCandidate(id: current.id, displayName: current.displayName,
            endpoint: DeviceEndpoint(host: current.endpoint.host, port: 550), route: current.route, protocols: current.protocols)
        await expect(.staleGeneration, context) { try await f.workflow.validate(obsolete, in: context) }
    }

    func testInstallationDiscoveryHoldsNoInventedDeviceGeneration() async throws {
        let f = try BonjourFixture(installationOnly: true)
        let context = f.context()
        XCTAssertNil(context.scope.deviceID)
        XCTAssertEqual(context.generations, ContextGenerations())
        let unrelated = DeviceRequestContext(operation: context.operation, scope: context.scope, generations: .init(device: .init(rawValue: 1)),
                                             deadline: context.deadline)
        await expect(.invalidInput, unrelated) { _ = try await f.workflow.browse(.sideJIT, context: unrelated) }
        XCTAssertEqual(f.transport.startCount, 0)
        let stream = try await f.workflow.browse(.sideJIT, context: context)
        f.transport.yield(1, services: [])
        f.transport.finish()
        var iterator = stream.makeAsyncIterator()
        let result = try await iterator.next()
        XCTAssertEqual(result?.scope.context, context)
        XCTAssertEqual(result?.services.count, 0)
        _ = try await iterator.next()
    }

    func testExactIPv6InterfaceScopeAndCanonicalAddress() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let interface = try M10ServerInterfaceID("en3")
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context, interface: interface)
        f.transport.yield(1, services: [f.service("private-rp", address: "[FE80:0000::4%en3]", interface: interface)])
        f.transport.finish()
        var iterator = stream.makeAsyncIterator()
        let snapshot = try await iterator.next()
        let endpoint = try XCTUnwrap(snapshot?.services.first?.endpoint)
        XCTAssertEqual(endpoint.host, "fe80::4")
        XCTAssertEqual(endpoint.interface, "en3")
        _ = try await iterator.next()
    }

    func testIPv6ScopeMismatchAndMalformedAddressesAreRejected() async throws {
        for address in ["fe80::1", "fe80::1%en4", "fe80:::1", "fe80::1\u{0}private-address"] {
            let f = try BonjourFixture()
            let context = f.context()
            let interface = try (address == "fe80::1" ? nil : M10ServerInterfaceID("en3"))
            let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
            f.transport.yield(1, services: [f.service("private-rp", address: address, interface: interface)])
            f.transport.finish()
            var iterator = stream.makeAsyncIterator()
            await expect(.invalidInput, context) { _ = try await iterator.next() }
        }
    }

    func testBoundsDuplicatesInvalidPortAndForeignBrowserFailClosed() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let first = f.service("private-peer")
        let second = f.service("private-other")
        var iterator = try await f.workflow.browse(.pairing([.remotePairing]), context: context, maximumResults: 1).makeAsyncIterator()
        f.transport.yield(1, services: [first, second])
        f.transport.finish()
        await expect(.invalidInput, context) { _ = try await iterator.next() }

        iterator = try await f.workflow.browse(.pairing([.remotePairing]), context: context).makeAsyncIterator()
        let foreign = try XCTUnwrap(f.transport.current)
        f.transport.yield(1, services: [first, first])
        f.transport.finish()
        await expect(.conflictingIdentity, context) { _ = try await iterator.next() }

        iterator = try await f.workflow.browse(.pairing([.remotePairing]), context: context).makeAsyncIterator()
        f.transport.yield(1, services: [f.service("private-peer", port: 0)])
        f.transport.finish()
        await expect(.invalidInput, context) { _ = try await iterator.next() }

        iterator = try await f.workflow.browse(.pairing([.remotePairing]), context: context).makeAsyncIterator()
        f.transport.yield(1, services: [first], attributedTo: foreign)
        f.transport.finish()
        await expect(.staleGeneration, context) { _ = try await iterator.next() }
        let stops = await f.drain.requests
        XCTAssertEqual(Set(stops.map(\.id)).count, 4)
    }

    func testBoundedHistoryRetainsAllCurrentResultsAndRejectsHistoryBeyondLimit() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let limit = DiscoveryRequest.maximumResults
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context, maximumResults: limit)
        var iterator = stream.makeAsyncIterator()
        f.transport.yield(1, services: (0..<limit).map { f.service("private-peer-\($0)") })
        let full = try await iterator.next()
        XCTAssertEqual(full?.services.count, limit)
        f.transport.yield(2, services: [f.service("private-extra")])
        f.transport.finish()
        await expect(.unavailable, context) { _ = try await iterator.next() }
    }

    func testExpiryAndGenerationChangeInvalidateResolvedObservations() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
        var iterator = stream.makeAsyncIterator()
        f.transport.yield(1, services: [f.service("private-peer", expires: 20)])
        let value = try await iterator.next()
        let candidate = try XCTUnwrap(value?.services.first)
        try await f.workflow.validate(candidate, in: context)
        f.clock.move(20)
        await expect(.staleGeneration, context) { try await f.workflow.validate(candidate, in: context) }
        await f.authority.setGeneration(.init(device: .init(rawValue: 2), pairing: .init(rawValue: 1)))
        f.transport.yield(2, services: [f.service("private-peer")])
        f.transport.finish()
        await expect(.staleGeneration, context) { _ = try await iterator.next() }
    }

    func testDeadlineStopsSilentBrowserAndNeverDispatchesAfterExpiry() async throws {
        let timer = BonjourTestTimer()
        let f = try BonjourFixture(sleep: { _ in try await timer.wait() })
        let context = f.context()
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
        var iterator = stream.makeAsyncIterator()
        await timer.waitUntilSleeping()
        f.clock.move(context.deadline.instant.uptimeNanoseconds)
        await timer.wake()
        await expect(.deadlineExceeded, context) { _ = try await iterator.next() }
        await expect(.deadlineExceeded, context) { _ = try await f.workflow.browse(.pairing([.remotePairing]), context: context) }
        let stops = await f.drain.requests
        XCTAssertEqual(f.transport.startCount, 1)
        XCTAssertEqual(stops.count, 1)
    }

    func testCancellationDrainsOriginalBrowserWithoutStartingAnother() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
        let task = Task {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }
        task.cancel()
        let result = try await task.value
        XCTAssertNil(result)
        await f.drain.waitForEntry()
        let requests = await f.drain.requests
        XCTAssertEqual(requests.map(\.context), [context])
        XCTAssertEqual(f.transport.startCount, 1)
    }

    func testFailureFencesCurrentObservationBeforeDrainAndKeepsPrimary() async throws {
        let f = try BonjourFixture()
        let context = f.context()
        await f.drain.suspendNext(fails: true)
        let stream = try await f.workflow.browse(.pairing([.remotePairing]), context: context)
        var iterator = stream.makeAsyncIterator()
        f.transport.yield(1, services: [f.service("private-peer")])
        let item = try await iterator.next()
        let candidate = try XCTUnwrap(item?.services.first)
        f.transport.finish(error: f.sourceFailure(context))
        await f.drain.waitForEntry()
        await expect(.staleGeneration, context) { try await f.workflow.validate(candidate, in: context) }
        await expect(.unavailable, context) { _ = try await f.workflow.browse(.pairing([.remotePairing]), context: context) }
        await f.drain.resume()
        await expect(.userRejected, context) { _ = try await iterator.next() }
        let unrelated = f.context()
        await expect(.unavailable, unrelated) { try await f.workflow.retryCleanup(for: unrelated) }
        try await f.workflow.retryCleanup(for: context)
        let requests = await f.drain.requests
        XCTAssertEqual(requests.map(\.context), [context, context])
    }

    private func expect(_ code: FailureCode, _ context: DeviceRequestContext,
                        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed discovery failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.operationID, context.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, context.operation.attemptID, file: file, line: line)
            for message in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(message.contains("private-"), file: file, line: line)
            }
        } catch {
            XCTFail("Expected redacted Failure", file: file, line: line)
        }
    }
}

private struct BonjourFixture {
    let scope: Scope
    let generations: ContextGenerations
    let clock = BonjourTestClock()
    let authority: BonjourTestAuthority
    let transport = BonjourTestTransport()
    let drain = BonjourTestDrain()
    let workflow: BonjourServiceDiscovery
    let remoteTypes: [BonjourServiceType]
    let lockdown: BonjourServiceType
    let printing: BonjourServiceType
    let http: BonjourServiceType

    init(installationOnly: Bool = false,
         sleep: @escaping BonjourServiceDiscovery.Sleep = { try await Task.sleep(nanoseconds: $0) }) throws {
        scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: installationOnly ? nil : .init(rawValue: UUID()))
        generations = installationOnly ? .init() : .init(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
        authority = BonjourTestAuthority(scope: scope, generations: generations)
        remoteTypes = try ["_remotepairing._tcp", "_remotepairing-manual-pairing._tcp.", "_remotepairing-pairable-host._tcp"]
            .map(BonjourServiceType.init)
        lockdown = try BonjourServiceType("_apple-mobdev2._tcp")
        printing = try BonjourServiceType("_ipp._tcp")
        http = try BonjourServiceType("_http._tcp")
        let transport = self.transport
        let drain = self.drain
        let authority = self.authority
        workflow = try BonjourServiceDiscovery(declared: Set(remoteTypes + [lockdown, printing, http]), clock: clock,
            admission: { _ in await authority.read() }, start: { transport.start($0) },
            stopAndDrain: { try await drain.close($0) }, sleep: sleep)
    }

    func context() -> DeviceRequestContext {
        .init(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
              scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 30_000_000_000)))
    }

    func service(_ name: String, type: BonjourServiceType? = nil, address: String = "private-host.local.",
                 port: UInt16 = 550, interface: M10ServerInterfaceID? = nil, observed: UInt64 = 10, expires: UInt64 = 1_000)
        -> BonjourResolvedService {
        .init(instance: name, type: type ?? remoteTypes[0], domain: "local.", address: address, port: port, interface: interface,
              observedAt: .init(uptimeNanoseconds: observed), expiresAt: .init(uptimeNanoseconds: expires))
    }

    func sourceFailure(_ context: DeviceRequestContext) -> Failure {
        Failure(classification: .init(domain: .authorization, code: .userRejected, phase: .observing, retry: .userAction,
                                     effectCertainty: .cancelled, recoveryAction: .none),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}

private final class BonjourTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ time: UInt64) { lock.withLock { self.time = time } }
}

private actor BonjourTestAuthority {
    let scope: Scope
    private var generations: ContextGenerations
    private var access: BonjourLocalNetworkAdmission.Access = .available

    init(scope: Scope, generations: ContextGenerations) {
        self.scope = scope
        self.generations = generations
    }
    func setAccess(_ access: BonjourLocalNetworkAdmission.Access) { self.access = access }
    func setGeneration(_ generations: ContextGenerations) { self.generations = generations }
    func read() -> BonjourLocalNetworkAdmission { .init(scope: scope, generations: generations, access: access) }
}

private final class BonjourTestTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var active: BonjourBrowseScope?
    private var output: AsyncThrowingStream<BonjourBrowseFrame, Error>.Continuation?
    private var starts = 0

    var current: BonjourBrowseScope? { lock.withLock { active } }
    var startCount: Int { lock.withLock { starts } }

    func start(_ request: BonjourBrowseScope) -> AsyncThrowingStream<BonjourBrowseFrame, Error> {
        lock.withLock {
            let (stream, continuation) = AsyncThrowingStream<BonjourBrowseFrame, Error>.makeStream(bufferingPolicy: .bufferingOldest(8))
            active = request
            output = continuation
            starts += 1
            return stream
        }
    }

    func yield(_ sequence: UInt64, services: [BonjourResolvedService], attributedTo: BonjourBrowseScope? = nil) {
        lock.withLock {
            guard let request = attributedTo ?? active else { return }
            output?.yield(.init(scope: request, sequence: sequence, services: services))
        }
    }

    func finish(error: Failure? = nil) {
        lock.withLock { output?.finish(throwing: error) }
    }
}

private actor BonjourTestDrain {
    private(set) var requests: [BonjourBrowseScope] = []
    private var entry: CheckedContinuation<Void, Never>?
    private var held: CheckedContinuation<Void, Never>?
    private var suspend = false
    private var fail = false

    func suspendNext(fails: Bool) {
        suspend = true
        fail = fails
    }

    func waitForEntry() async {
        guard requests.isEmpty else { return }
        await withCheckedContinuation { entry = $0 }
    }

    func close(_ request: BonjourBrowseScope) async throws {
        requests.append(request)
        entry?.resume()
        entry = nil
        if suspend {
            suspend = false
            await withCheckedContinuation { held = $0 }
        }
        if fail {
            fail = false
            throw NSError(domain: "private-cleanup-1616", code: 4)
        }
    }

    func resume() {
        held?.resume()
        held = nil
    }
}

private actor BonjourTestTimer {
    private var entry: CheckedContinuation<Void, Never>?
    private var sleeper: CheckedContinuation<Void, Never>?

    func waitUntilSleeping() async {
        guard sleeper == nil else { return }
        await withCheckedContinuation { entry = $0 }
    }

    func wait() async throws {
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                sleeper = $0
                entry?.resume()
                entry = nil
            }
        } onCancel: {
            Task { await self.wake() }
        }
        try Task.checkCancellation()
    }

    func wake() {
        sleeper?.resume()
        sleeper = nil
    }
}
