@_spi(PrivateStore) import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0012Tests: XCTestCase {
    func testBulkDeletionPreservesTheLeasedFileAndReportsOnlyConfirmedRemoval() async throws {
        let f = try DeletionFixture()
        defer { f.storage.cleanup() }
        let (artifact, removable) = try await f.storage.place(Data("disposable fixture".utf8), operation: f.operation)
        let (_, held) = try await f.storage.place(Data("retained fixture".utf8), operation: f.operation)
        let fileScope = try f.fileScope([.delete, .read])
        let reader = try await f.storage.files.files(.read(held, leaseDeadline: f.deadline), authorization: fileScope)
        guard case .readLease = reader.outcome else { return XCTFail("Expected the fixture read lease.") }

        let request = try f.request([f.delete(removable), f.delete(held)])
        let states: [UUID: StorageExplorerDeletion.TargetState] = [removable.id: .removable(removable), held.id: .activeLease]
        let owner = DeletionFixtureOwner(f, approved: request, states: states, mutation: { _, file in
            do {
                let receipt = try await f.storage.files.files(.remove(file, expectedRevision: file.revision), authorization: fileScope)
                guard case .removed(let observed) = receipt.outcome, observed == file else { return f.uncertain(.unknownOutcome) }
                return .committed(f.effect(subjects: [.artifact(artifact.id)]), revision: .init(rawValue: 8))
            } catch {
                return f.uncertain(.unknownOutcome)
            }
        })
        let result = try await f.workflow(owner).delete(request, authorization: f.authorization(for: request))
        XCTAssertEqual(result.results.map(\.actionID), request.actions.map(\.id))
        guard case .committed(let effect, let revision) = result.results[0].outcome else {
            return XCTFail("Expected confirmed removal of the exact selected file.")
        }
        XCTAssertEqual(effect.subjectIDs, [EvidenceSubjectID.artifact(artifact.id)])
        XCTAssertEqual(revision.rawValue, 8)
        XCTAssertEqual(result.lastGoodRevision, revision)
        assertFailed(result.results[1], .unavailable)
        let retired = await owner.retired
        XCTAssertEqual(retired, [removable.id])
        let stillReadable = try await f.storage.files.files(.read(held, leaseDeadline: f.deadline), authorization: fileScope)
        guard case .readLease(let retained) = stillReadable.outcome else { return XCTFail("The held file must remain available.") }
        XCTAssertEqual(retained.file, held)
        await expect(.staleGeneration) {
            _ = try await f.storage.files.files(.read(removable, leaseDeadline: f.deadline), authorization: fileScope)
        }
    }

    func testSecretStoreAndUnownedRootsAreRefusedBeforeRetirement() async throws {
        let f = try DeletionFixture()
        defer { f.storage.cleanup() }
        let target = try f.reference()
        let request = try f.request([f.delete(target)])
        for state: StorageExplorerDeletion.TargetState in [.secretRoot, .storeRoot, .unownedRoot] {
            let owner = DeletionFixtureOwner(f, approved: request, states: [target.id: state])
            let receipt = try await f.workflow(owner).delete(request, authorization: f.authorization(for: request))
            assertFailed(receipt.results[0], .userRejected)
            XCTAssertEqual(receipt.lastGoodRevision, request.expectedRevision)
            let retired = await owner.retired
            XCTAssertTrue(retired.isEmpty)
        }
    }

    func testForeignRootRevisionAndIdentityAreNeverPassedToTheOwnerWriter() async throws {
        let f = try DeletionFixture()
        defer { f.storage.cleanup() }
        let expected = try f.reference()
        let request = try f.request([f.delete(expected)])
        let substitutions = try [
            f.reference(id: expected.id, rootID: UUID()),
            f.reference(id: expected.id, revision: 3),
            f.reference(id: UUID()),
        ]
        for substitution in substitutions {
            let owner = DeletionFixtureOwner(f, approved: request, states: [expected.id: .removable(substitution)])
            let receipt = try await f.workflow(owner).delete(request, authorization: f.authorization(for: request))
            assertFailed(receipt.results[0], .staleGeneration)
            let retired = await owner.retired
            XCTAssertTrue(retired.isEmpty)
        }
    }

    func testReviewCannotBeRetargetedOrReusedAndStaleScopesCannotRun() async throws {
        let f = try DeletionFixture()
        defer { f.storage.cleanup() }
        let original = try f.reference()
        let replacement = try f.reference()
        let actionID = MaintenanceActionID(rawValue: UUID())
        let reviewed = try f.request([f.delete(original, id: actionID)])
        let retargeted = try f.request([f.delete(replacement, id: actionID)])
        let authorization = try f.authorization(for: reviewed)
        let owner = DeletionFixtureOwner(f, approved: reviewed, states: [replacement.id: .removable(replacement)])
        await expect(.userRejected) { _ = try await f.workflow(owner).delete(retargeted, authorization: authorization) }
        let consumed = DeletionFixtureOwner(f, approved: reviewed, approvalWasConsumed: true)
        await expect(.userRejected) { _ = try await f.workflow(consumed).delete(reviewed, authorization: authorization) }

        let foreignScope = try Scope(installationID: InstallationID(UUID()))
        let foreign = DeletionFixtureOwner(f, approved: reviewed, authority: f.authority(scope: foreignScope))
        await expect(.staleGeneration) { _ = try await f.workflow(foreign).delete(reviewed, authorization: authorization) }
        let advanced = DeletionFixtureOwner(f, approved: reviewed, revision: .init(rawValue: 8))
        await expect(.staleGeneration) { _ = try await f.workflow(advanced).delete(reviewed, authorization: authorization) }
        for coordinator in [owner, consumed, foreign, advanced] {
            let lookedUp = await coordinator.lookedUp
            XCTAssertTrue(lookedUp.isEmpty)
        }
    }

    func testDeadlineAndCancellationAfterLookupPreventDispatch() async throws {
        let f = try DeletionFixture()
        defer { f.storage.cleanup() }
        let target = try f.reference()
        let request = try f.request([f.delete(target)])
        let authorization = try f.authorization(for: request)
        let cancelled = DeletionFixtureOwner(f, approved: request, states: [target.id: .removable(target)], onLookup: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let inner = try await Task { try await f.workflow(cancelled).delete(request, authorization: authorization) }.value
        assertFailed(inner.results[0], .cancelled)
        let cancelledRead = DeletionFixtureOwner(f, approved: request, states: [target.id: .removable(target)],
                                                onLookup: { throw CancellationError() })
        let interrupted = try await f.workflow(cancelledRead).delete(request, authorization: authorization)
        assertFailed(interrupted.results[0], .cancelled)
        let expired = DeletionFixtureOwner(f, approved: request, states: [target.id: .removable(target)],
                                           onLookup: { f.clock.expire() })
        let timed = try await f.workflow(expired).delete(request, authorization: authorization)
        assertFailed(timed.results[0], .deadlineExceeded)
        for coordinator in [cancelled, cancelledRead, expired] {
            let retired = await coordinator.retired
            XCTAssertTrue(retired.isEmpty)
        }
    }

    func testUncertainEffectRetainsItsRecoveryIdentityAndStopsFurtherDeletion() async throws {
        let f = try DeletionFixture()
        defer { f.storage.cleanup() }
        let targets = try [f.reference(), f.reference(), f.reference()]
        let request = try f.request(targets.map { f.delete($0) })
        for code: FailureCode in [.partialEffect, .unknownOutcome] {
            let states = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, StorageExplorerDeletion.TargetState.removable($0)) })
            let owner = DeletionFixtureOwner(f, approved: request, states: states, mutation: { _, file in
                if file.id == targets[0].id { return .committed(f.effect(subjects: []), revision: .init(rawValue: 8)) }
                return f.uncertain(code)
            })
            let result = try await f.workflow(owner).delete(request, authorization: f.authorization(for: request))
            XCTAssertEqual(result.results[1].outcome, f.uncertain(code))
            assertFailed(result.results[2], .unavailable)
            XCTAssertEqual(result.lastGoodRevision.rawValue, 8)
            let retired = await owner.retired
            XCTAssertEqual(retired, [targets[0].id, targets[1].id])
        }
    }

    func testMixedMaintenanceRequestIsRejectedWithoutOwnerAdmission() async throws {
        let f = try DeletionFixture()
        defer { f.storage.cleanup() }
        let target = try f.reference()
        let request = try f.request([f.delete(target),
            .renameFile(id: .init(rawValue: UUID()), fileID: target.id, expectedRevision: target.revision,
                        rootID: target.rootID, owner: target.owner, destinationName: SanitizedFileName("other"))])
        let owner = DeletionFixtureOwner(f, approved: request)
        await expect(.invalidInput) { _ = try await f.workflow(owner).delete(request, authorization: f.authorization(for: request)) }
        let admitted = await owner.admissionCount
        XCTAssertEqual(admitted, 0)
    }

    private func assertFailed(_ result: MaintenanceActionResult, _ code: FailureCode,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed(let failure) = result.outcome else { return XCTFail("Expected refusal.", file: file, line: line) }
        XCTAssertEqual(failure.code, code, file: file, line: line)
        XCTAssertFalse(String(reflecting: result).contains(result.actionID.rawValue.uuidString), file: file, line: line)
    }

    private func expect(_ code: FailureCode, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed failure.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let operation = failure.operationID {
                XCTAssertFalse(String(reflecting: failure).localizedCaseInsensitiveContains(operation.rawValue.uuidString),
                               file: file, line: line)
            }
        } catch {
            XCTFail("Expected a typed failure.", file: file, line: line)
        }
    }
}

private struct DeletionFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let operation: OperationIdentity
    let clock = DeletionTestClock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let recoveryEffect = EffectID(rawValue: UUID())
    var deadline: MonotonicDeadline { storage.deadline }

    init() throws {
        storage = try ArtifactRepositoryFixture()
        operation = storage.newOperation()
    }

    func authority(scope: Scope? = nil) -> StorageExplorerAndExport.Authority {
        .init(scope: scope ?? storage.scope, generations: storage.generations, configurationRevision: .init(rawValue: 4))
    }

    func fileScope(_ actions: Set<FileAction> = [.delete]) throws -> FileScope {
        try .init(rootID: storage.rootID, owner: .artifacts, operation: operation, scope: storage.scope,
                  generations: storage.generations, allowedActions: actions, deadline: deadline)
    }

    func reference(id: UUID = UUID(), rootID: UUID? = nil, revision: UInt64 = 2) throws -> ProtectedFileReference {
        try .init(id: id, rootID: rootID ?? storage.rootID, owner: .artifacts, operation: operation,
                  scope: storage.scope, generations: storage.generations,
                  digest: SHA256Digest(bytes: Data(repeating: 1, count: 32)), byteCount: 1, revision: revision)
    }

    func delete(_ file: ProtectedFileReference, id: MaintenanceActionID = .init(rawValue: UUID())) -> MaintenanceAction {
        .deleteFile(id: id, fileID: file.id, expectedRevision: file.revision, rootID: file.rootID, owner: file.owner)
    }

    func request(_ actions: [MaintenanceAction]) throws -> MaintenanceRequest {
        let context = try FrozenContext(operationID: operation.operationID, scope: storage.scope,
            configurationRevision: authority().configurationRevision, generations: storage.generations,
            deadline: .init(instant: wall.addingTimeInterval(30)), interactionPolicy: .foreground)
        return try MaintenanceRequest(operation: operation, context: context, expectedRevision: .init(rawValue: 7), actions: actions)
    }

    func authorization(for request: MaintenanceRequest) throws -> MaintenanceAuthorization {
        let decision = try DecisionRequest(id: .init(rawValue: UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: storage.generations, deadline: deadline, choices: [.approve, .reject])
        return try .init(operation: operation, context: request.context, authority: request.authority,
            authorizedActionIDs: Set(request.actions.map(\.id)), decisionRequest: decision,
            answer: .init(requestID: decision.id, operationID: operation.operationID, attemptID: operation.attemptID,
                          generations: storage.generations, choice: .approve), fileScope: fileScope())
    }

    func effect(subjects: [EvidenceSubjectID]) -> EffectReceipt {
        .init(operationID: operation.operationID, effectID: .init(rawValue: UUID()), scope: storage.scope,
              generations: storage.generations, subjectIDs: subjects, recordedAt: wall,
              certainty: .confirmed, evidence: .init(level: .independentlyObserved))
    }

    func uncertain(_ code: FailureCode) -> MaintenanceActionOutcome {
        let certainty: EffectCertainty = code == .partialEffect ? .partial : .unknown
        let failure = Failure(classification: .init(domain: .persistence, code: code, phase: .observing,
            retry: .afterReconciliation, effectCertainty: certainty, recoveryAction: .reconcileEffect),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: storage.scope)
        return code == .partialEffect ? .partial(failure, recoveryEffectID: recoveryEffect)
                                      : .unknown(failure, recoveryEffectID: recoveryEffect)
    }

    func workflow(_ owner: DeletionFixtureOwner) -> StorageExplorerDeletion {
        .init(withOwnerAdmission: { _, _, body in try await owner.coordinate(body) }, clock: clock, wallClock: { wall })
    }
}

private actor DeletionFixtureOwner {
    private let fixture: DeletionFixture
    private let approved: MaintenanceRequest
    private let authority: StorageExplorerAndExport.Authority
    private let revision: DiagnosticRevision
    private let approvalWasConsumed: Bool
    private let states: [UUID: StorageExplorerDeletion.TargetState]
    private let onLookup: @Sendable () throws -> Void
    private let mutation: (@Sendable (MaintenanceActionID, ProtectedFileReference) async -> MaintenanceActionOutcome)?
    private(set) var admissionCount = 0
    private(set) var lookedUp: [UUID] = []
    private(set) var retired: [UUID] = []

    init(_ fixture: DeletionFixture, approved: MaintenanceRequest, authority: StorageExplorerAndExport.Authority? = nil,
         revision: DiagnosticRevision? = nil, approvalWasConsumed: Bool = false,
         states: [UUID: StorageExplorerDeletion.TargetState] = [:], onLookup: @escaping @Sendable () throws -> Void = {},
         mutation: (@Sendable (MaintenanceActionID, ProtectedFileReference) async -> MaintenanceActionOutcome)? = nil) {
        self.fixture = fixture
        self.approved = approved
        self.authority = authority ?? fixture.authority()
        self.revision = revision ?? approved.expectedRevision
        self.approvalWasConsumed = approvalWasConsumed
        self.states = states
        self.onLookup = onLookup
        self.mutation = mutation
    }

    func coordinate(_ body: @Sendable (StorageExplorerDeletion.OwnerAdmission) async throws -> MaintenanceReceipt) async throws -> MaintenanceReceipt {
        admissionCount += 1
        return try await body(.init(approvedRequest: approved, authority: authority, revision: revision,
            approvalWasConsumed: approvalWasConsumed, lookup: { try await self.lookup($0) },
            retire: { await self.remove($0, $1) }))
    }

    private func lookup(_ id: UUID) throws -> StorageExplorerDeletion.TargetState {
        lookedUp.append(id)
        try onLookup()
        return states[id] ?? .unownedRoot
    }

    private func remove(_ action: MaintenanceActionID, _ file: ProtectedFileReference) async -> MaintenanceActionOutcome {
        retired.append(file.id)
        if let mutation { return await mutation(action, file) }
        return fixture.uncertain(.unknownOutcome)
    }
}

private final class DeletionTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func expire() { lock.withLock { instant = MonotonicInstant(uptimeNanoseconds: 10_000_000_000) } }
}
