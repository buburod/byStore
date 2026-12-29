import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTANI0008Tests: XCTestCase {
    func testFreshProtectedImportRequiresCurrentProvisioningReadbackBeforeLease() async throws {
        let f = try LocalFixture()
        let port = LocalPort(f)
        let workflow = f.workflow(port)
        let lease = try await workflow.acquire(f.request, matching: f.status)
        try lease.validate(request: f.request, currentScope: f.request.scope, at: f.clock.now())
        XCTAssertEqual(lease.headers, f.headers)
        let inputs = await port.inputs
        let stored = await port.state
        XCTAssertEqual(inputs, [.provision(replacing: nil)])
        XCTAssertEqual(stored, f.ready)
        for value in [String(reflecting: lease), String(reflecting: f.admission)] {
            XCTAssertFalse(value.contains("private-fixture"))
        }
        try await workflow.release(lease)
        try await workflow.release(lease)
        await expect(.staleGeneration) { _ = try await workflow.acquire(f.request, matching: f.status) }
    }

    func testRetainedRemoteODAUsesOnlySameLocalOriginAndLeavesRevisionUntouched() async throws {
        let f = try LocalFixture(remoteODA: true)
        let port = LocalPort(f, prior: f.ready)
        let workflow = f.workflow(port)
        let lease = try await workflow.acquire(f.request, matching: f.status)
        let inputs = await port.inputs
        let origins = await port.origins
        let state = await port.state
        XCTAssertEqual(inputs, [.reuse(f.ready)])
        XCTAssertEqual(origins, [f.admission.origin])
        XCTAssertEqual(state, f.ready)
        try await workflow.release(lease)
    }

    func testMissingRightsOrUnavailableLocalCapabilityNeverDispatches() async throws {
        let f = try LocalFixture()
        let absent = LocalPort(f, mode: .missingRights)
        await expect(.unavailable) {
            _ = try await f.workflow(absent).acquire(f.request, matching: f.status)
        }
        let status = f.statusRequiringApproval()
        let unavailable = LocalPort(f)
        await expect(.unavailable) {
            _ = try await f.workflow(unavailable).acquire(f.request, matching: status)
        }
        let absentReads = await absent.reads
        let unavailableCalls = await unavailable.authorityReads
        XCTAssertEqual(absentReads, 0)
        XCTAssertEqual(unavailableCalls, 0)
    }

    func testWrongEngineIdentityABIAndPackageDigestRejectBeforeReadingState() async throws {
        for mode in [LocalPort.Mode.wrongArtifact, .wrongABI, .badDigest] {
            let f = try LocalFixture()
            let port = LocalPort(f, mode: mode)
            await expect(.invalidInput) { _ = try await f.workflow(port).acquire(f.request, matching: f.status) }
            let reads = await port.reads
            let inputs = await port.inputs
            XCTAssertEqual(reads, 0)
            XCTAssertTrue(inputs.isEmpty)
        }
    }

    func testMissingLibraryAndExhaustedWorkNeverReplaceLastGoodOrRetry() async throws {
        for (mode, code) in [(LocalPort.Mode.missingLibrary, FailureCode.unavailable), (.stalled, .deadlineExceeded)] {
            let f = try LocalFixture()
            let port = LocalPort(f, prior: f.ready, mode: mode)
            await expect(code) { _ = try await f.workflow(port).acquire(f.request, matching: f.status) }
            let inputs = await port.inputs
            let stored = await port.state
            XCTAssertEqual(inputs, [.reuse(f.ready)])
            XCTAssertEqual(stored, f.ready)
        }
    }

    func testCorruptOrUnrelatedRetainedStateCannotBecomeFreshProvisioning() async throws {
        let f = try LocalFixture()
        let quarantined = try f.state(.quarantined)
        let wrongManifest = try f.state(.ready, manifest: LocalFixture.digest(99))
        let wrongGeneration = try f.state(.ready, generations: .init(account: .init(rawValue: 77)))
        for (prior, code) in [(quarantined, FailureCode.unavailable), (wrongManifest, .invalidInput), (wrongGeneration, .staleGeneration)] {
            let port = LocalPort(f, prior: prior)
            await expect(code) { _ = try await f.workflow(port).acquire(f.request, matching: f.status) }
            let inputs = await port.inputs
            let unchanged = await port.state
            XCTAssertTrue(inputs.isEmpty)
            XCTAssertEqual(unchanged, prior)
        }
    }

    func testCancellationBeforeReadAndInExecutionDeliversNoLease() async throws {
        let f = try LocalFixture()
        let port = LocalPort(f, mode: .cancelledDuringExecution)
        let workflow = f.workflow(port)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await expect(.cancelled) { _ = try await workflow.acquire(f.request, matching: f.status) }
        }
        await cancelled.value
        let before = await port.authorityReads
        XCTAssertEqual(before, 0)
        let during = Task {
            await expect(.cancelled) { _ = try await workflow.acquire(f.request, matching: f.status) }
        }
        await during.value
        let inputs = await port.inputs
        let state = await port.state
        XCTAssertEqual(inputs.count, 1)
        XCTAssertNil(state)
    }

    func testWithdrawnAuthorityAfterProvisioningRetainsExactOriginalForReconciliation() async throws {
        let f = try LocalFixture()
        let port = LocalPort(f, mode: .withdrawnAfterExecution)
        let workflow = f.workflow(port)
        await expectRecovery(.staleGeneration, request: f.request) {
            _ = try await workflow.acquire(f.request, matching: f.status)
        }
        await expect(.unavailable) { _ = try await workflow.acquire(f.request, matching: f.status) }
        let foreign = try f.otherRequest()
        await expect(.staleGeneration) { try await workflow.reconcileAcquisition(foreign) }
        try await workflow.reconcileAcquisition(f.request)
        let inputs = await port.inputs
        let recovered = await port.reconciled
        let state = await port.state
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(recovered, [f.admission])
        XCTAssertEqual(state, f.ready)
        await expect(.staleGeneration) { _ = try await workflow.acquire(f.request, matching: f.status) }
    }

    func testUnconfirmedFreshResultAndCleanupFailureNeverPublishAnExchange() async throws {
        let f = try LocalFixture()
        let unconfirmed = LocalPort(f, mode: .unconfirmed)
        let workflow = f.workflow(unconfirmed)
        await expectRecovery(.staleGeneration, request: f.request) {
            _ = try await workflow.acquire(f.request, matching: f.status)
        }
        let missing = await unconfirmed.state
        XCTAssertNil(missing)
        let cleanup = LocalPort(f, mode: .uncertainCleanup)
        let other = f.workflow(cleanup)
        do {
            _ = try await other.acquire(f.request, matching: f.status)
            XCTFail("Uncertain cleanup must fence new work.")
        } catch let problem as ProviderCleanupRecoveryFailure {
            XCTAssertEqual(problem.primaryFailure.operationID, f.request.operation.operationID)
            XCTAssertEqual(problem.cleanupFailure.code, .unknownOutcome)
            XCTAssertEqual(problem.recoveryResourceID, LocalFixture.cleanup)
            XCTAssertFalse(String(reflecting: problem).contains("private-fixture"))
        }
        try await other.reconcileAcquisition(f.request)
        let cleaned = await cleanup.reconciledResource
        XCTAssertEqual(cleaned, LocalFixture.cleanup)
    }

    func testForeignProviderAndConcurrentAdmissionCannotStartAnotherExecution() async throws {
        let f = try LocalFixture()
        let port = LocalPort(f)
        let wait = LocalGate()
        let workflow = f.workflow(port, gate: wait)
        let other = try f.otherRequest(foreignScope: true)
        await expect(.staleGeneration) { _ = try await workflow.acquire(other, matching: f.status) }
        let first = Task { try await workflow.acquire(f.request, matching: f.status) }
        await wait.entered()
        await expect(.unavailable) { _ = try await workflow.acquire(f.request, matching: f.status) }
        await wait.finish()
        let lease = try await first.value
        try await workflow.release(lease)
        let inputs = await port.inputs
        XCTAssertEqual(inputs.count, 1)
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected typed rejection.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-fixture"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error type.", file: file, line: line)
        }
    }

    private func expectRecovery(_ code: FailureCode, request: AnisetteRequest,
                                file: StaticString = #filePath, line: UInt = #line,
                                _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected exact acquisition recovery.", file: file, line: line)
        } catch let recovery as ProviderAcquisitionRecoveryFailure {
            XCTAssertEqual(recovery.primaryFailure.code, code, file: file, line: line)
            XCTAssertEqual(recovery.operationID, request.operation.operationID, file: file, line: line)
            XCTAssertEqual(recovery.attemptID, request.operation.attemptID, file: file, line: line)
            XCTAssertFalse(String(reflecting: recovery).contains("private-fixture"), file: file, line: line)
        } catch {
            XCTFail("Unexpected recovery type.", file: file, line: line)
        }
    }
}

private struct LocalFixture: Sendable {
    let clock = LocalClock()
    let request: AnisetteRequest
    let admission: OnDeviceAnisette.Admission
    let headers: AnisetteHeaders
    let ready: ProviderStateSnapshot

    var status: ProviderRuntimeStatus { admission.status }

    init(remoteODA: Bool = false) throws {
        let scope = try Self.scope(31)
        let generations = ContextGenerations(account: .init(rawValue: 2), session: .init(rawValue: 3))
        let request = try AnisetteRequest(operation: Self.operation(1), scope: scope,
            purpose: .init(rawValue: "local-exchange"), deadline: .init(instant: .init(uptimeNanoseconds: 50)))
        let status = ProviderRuntimeStatus(scope: scope, revision: .init(rawValue: 6), generations: generations,
            selection: .local(providerID: scope.providerID), availability: .available,
            localCapability: .init(implementation: .verified, technicalQualification: .verified, rights: .verified,
                                   executionGates: .verified, ownerAuthorization: .verified), requiresDrain: true)
        let storage = try scope.protectedStorageScope()
        let package = try ProtectedFileReference(id: Self.id(7), rootID: Self.id(8), owner: .anisette,
            operation: request.operation, scope: storage, generations: generations, digest: Self.digest(2),
            byteCount: 48, revision: 1)
        let origin = try remoteODA ? OnDeviceAnisette.Origin.remoteODA(approvedChannel: Self.digest(4))
            : .protectedImport(approvedOrigin: Self.digest(5))
        let admission = try OnDeviceAnisette.Admission(request: request, status: status,
            product: .init(abi: 1, artifact: Self.digest(3)), rights: Self.digest(6), origin: origin,
            package: package, approvedPackageDigest: package.digest, manifestDigest: Self.digest(8),
            stateID: .init(rawValue: Self.id(14)))
        self.request = request
        self.admission = admission
        headers = try AnisetteHeaders(entries: [
            .init(key: .machineID, value: .init(rawValue: "private-fixture-mid")),
            .init(key: .oneTimePassword, value: .init(rawValue: "private-fixture-otp"))
        ])
        ready = try Self.state(.ready, admission: admission)
    }

    func state(_ status: ADIProvisioningStatus, manifest: SHA256Digest? = nil,
               generations: ContextGenerations? = nil) throws -> ProviderStateSnapshot {
        try Self.state(status, admission: admission, manifest: manifest, generations: generations)
    }

    private static func state(_ status: ADIProvisioningStatus, admission: OnDeviceAnisette.Admission,
                              manifest: SHA256Digest? = nil, generations: ContextGenerations? = nil) throws -> ProviderStateSnapshot {
        let scope = admission.request.scope
        let storage = try scope.protectedStorageScope()
        let generations = generations ?? admission.status.generations
        func reference(_ key: UInt8) -> SecretRef {
            SecretRef(id: id(key), owner: .anisette, purpose: .providerState, scope: storage,
                      generations: generations, protectionClass: .providerState)
        }
        return try ProviderStateSnapshot(stateID: admission.stateID, scope: scope, revision: .init(rawValue: 1),
            provisioningStatus: status, adiIdentifierReference: status == .ready ? reference(15) : nil,
            adiBlobReference: status == .ready ? reference(16) : nil,
            libraryManifestDigest: manifest ?? admission.manifestDigest, protectedGenerations: generations)
    }

    func statusRequiringApproval() -> ProviderRuntimeStatus {
        .init(scope: status.scope, revision: status.revision, generations: status.generations, selection: status.selection,
              availability: .available, localCapability: .unknown, requiresDrain: true)
    }

    func otherRequest(foreignScope: Bool = false) throws -> AnisetteRequest {
        try .init(operation: Self.operation(2), scope: foreignScope ? Self.scope(32) : request.scope,
                  purpose: request.purpose, deadline: request.deadline)
    }

    func workflow(_ port: LocalPort, gate: LocalGate? = nil) -> OnDeviceAnisette {
        .init(scope: request.scope, linkedProduct: admission.product, clock: clock,
              current: { _ in try await port.current() }, readState: { _ in await port.read() },
              execute: { admission, state in
                  if let gate { await gate.pause() }
                  return try await port.run(admission, state)
              }, reconcile: { await port.reconcile($0, resource: $1) })
    }

    static let cleanup = id(41)
    static func digest(_ n: UInt8) throws -> SHA256Digest { try .init(bytes: Data(repeating: n, count: 32)) }

    private static func scope(_ n: UInt8) throws -> ProviderScope {
        try .init(installationID: InstallationID(id(9)), owner: .account(AccountID(id(n))),
            revision: .init(providerID: ProviderID("private-fixture-local"), configurationRevision: .init(rawValue: 2),
                            generation: .init(rawValue: 4)))
    }
    private static func operation(_ n: UInt8) -> OperationIdentity {
        .init(operationID: .init(id(n+50)), attemptID: .init(id(n+60)), requestID: .init(id(n+70)))
    }
    private static func id(_ n: UInt8) -> UUID {
        UUID(uuid: (0,0,0,0,0,0,0x40,0,0x80,0,0,0,0,0,0,n))
    }
}

private actor LocalPort {
    enum Mode: Equatable {
        case ready, missingRights, wrongArtifact, wrongABI, badDigest, missingLibrary, stalled
        case cancelledDuringExecution, withdrawnAfterExecution, unconfirmed, uncertainCleanup
    }

    let fixture: LocalFixture
    let mode: Mode
    private(set) var state: ProviderStateSnapshot?
    private(set) var reads = 0
    private(set) var authorityReads = 0
    private(set) var inputs: [OnDeviceAnisette.StateInput] = []
    private(set) var origins: [OnDeviceAnisette.Origin] = []
    private(set) var reconciled: [OnDeviceAnisette.Admission] = []
    private(set) var reconciledResource: UUID?

    init(_ fixture: LocalFixture, prior: ProviderStateSnapshot? = nil, mode: Mode = .ready) {
        self.fixture = fixture
        self.state = prior
        self.mode = mode
    }

    func current() throws -> OnDeviceAnisette.Admission? {
        authorityReads += 1
        if mode == .missingRights || (mode == .withdrawnAfterExecution && !inputs.isEmpty) { return nil }
        let a = fixture.admission
        return try .init(request: a.request, status: a.status,
            product: .init(abi: mode == .wrongABI ? 2 : a.product.abi,
                           artifact: mode == .wrongArtifact ? LocalFixture.digest(77) : a.product.artifact),
            rights: a.rights, origin: a.origin, package: a.package,
            approvedPackageDigest: mode == .badDigest ? LocalFixture.digest(88) : a.approvedPackageDigest,
            manifestDigest: a.manifestDigest, stateID: a.stateID)
    }

    func read() -> ProviderStateSnapshot? {
        reads += 1
        return state
    }

    func run(_ admission: OnDeviceAnisette.Admission, _ input: OnDeviceAnisette.StateInput) throws -> OnDeviceAnisette.Execution {
        inputs.append(input)
        origins.append(admission.origin)
        switch mode {
        case .missingLibrary:
            throw failure(.unavailable)
        case .stalled:
            fixture.clock.expire()
            throw failure(.deadlineExceeded)
        case .cancelledDuringExecution:
            withUnsafeCurrentTask { $0?.cancel() }
            throw failure(.cancelled, certainty: .cancelled)
        case .uncertainCleanup:
            throw ProviderCleanupRecoveryFailure(primaryFailure: failure(.unavailable),
                cleanupFailure: failure(.unknownOutcome, certainty: .unknown), recoveryResourceID: LocalFixture.cleanup)
        default:
            break
        }
        let result: ProviderStateSnapshot
        switch input {
        case .reuse(let prior): result = prior
        case .provision:
            result = fixture.ready
            if mode != .unconfirmed { state = result }
        }
        return .init(admission: admission, state: result, headers: fixture.headers)
    }

    func reconcile(_ admission: OnDeviceAnisette.Admission, resource: UUID?) {
        reconciled.append(admission)
        reconciledResource = resource
    }

    private func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        .init(classification: .init(domain: .authentication, code: code, phase: .acquiring,
            retry: certainty == .unknown ? .afterReconciliation : .newAttempt, effectCertainty: certainty,
            recoveryAction: certainty == .unknown ? .reconcileEffect : .none))
    }
}

private actor LocalGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var worker: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            worker = continuation
            waiting?.resume()
            waiting = nil
        }
    }

    func entered() async {
        if worker == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func finish() {
        worker?.resume()
        worker = nil
    }
}

private final class LocalClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time = MonotonicInstant(uptimeNanoseconds: 1)

    func now() -> MonotonicInstant { lock.withLock { time } }
    func expire() { lock.withLock { time = .init(uptimeNanoseconds: 50) } }
}
