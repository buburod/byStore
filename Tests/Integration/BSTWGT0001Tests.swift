@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import Foundation
import XCTest

@MainActor
final class BSTWGT0001Tests: XCTestCase {
    func testCreateReadReplaceAndReopenCurrentProjection() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let repo = try f.repository(store)
        let first = try f.projection(1)
        let created = try await repo.publish(first, expectedRevision: 0)
        XCTAssertEqual(created.rawValue, 1)
        let firstRead = try await repo.read(f.query())
        XCTAssertEqual(firstRead, first)
        let replay = try await repo.publish(first, expectedRevision: 0)
        XCTAssertEqual(replay, created)
        let next = try f.projection(2)
        _ = try await repo.publish(next, expectedRevision: 1)
        await expect(.staleGeneration) { _ = try await repo.publish(try f.projection(3), expectedRevision: 1) }
        await expect(.staleGeneration) { _ = try await repo.read(f.query(minimum: 3)) }
        try await store.close()

        let reopened = try await f.storage.open()
        let owner = try f.repository(reopened)
        let read = try await owner.read(f.query())
        XCTAssertEqual(read, next)
        try await reopened.close()
    }

    func testDuplicateIdentityRequiresExactPayload() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let repo = try f.repository(store)
        let first = try f.projection(1)
        _ = try await repo.publish(first, expectedRevision: 0)
        await expect(.integrityFailure) {
            _ = try await repo.publish(f.projection(1, name: "example.private-conflict"), expectedRevision: 0)
        }
        let read = try await repo.read(f.query())
        XCTAssertEqual(read, first)
    }

    func testAccountTransitionKeepsIdenticalAppLabelsAndSlotsIsolated() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let originalContext = try f.accountContext()
        let newContext = try f.accountContext()
        let first = try f.projection(1, context: originalContext)
        let other = try f.projection(2, context: newContext)
        let firstRepo = try f.repository(store, context: originalContext)
        _ = try await firstRepo.publish(first, expectedRevision: 0)
        let secondRepo = try f.repository(store, context: newContext)
        await expect(.unavailable) { _ = try await secondRepo.read(f.query(context: newContext)) }
        _ = try await secondRepo.publish(other, expectedRevision: 1)
        let current = try await secondRepo.read(f.query(context: newContext))
        XCTAssertEqual(current, other)
        await expect(.unavailable) { _ = try await firstRepo.read(f.query(context: originalContext)) }
    }

    func testStaleDisplayRequiresSameScopeAndOnlyCurrentProjectionAllowsNavigation() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let writer = try f.repository(store)
        let first = try f.projection(1)
        _ = try await writer.publish(first, expectedRevision: 0)
        let action = try f.action(first)
        let envelope = try await writer.action(action)
        XCTAssertEqual(envelope.kind, .openApplication)
        XCTAssertEqual(envelope.selection, .installedApplication(f.application))
        let staleReader = try f.repository(store, now: first.expiresAt)
        let stale = try await staleReader.read(f.query())
        XCTAssertEqual(stale.freshness(at: first.expiresAt), .stale)
        await expect(.deadlineExceeded) { _ = try await staleReader.read(f.query(freshness: .currentOnly)) }
        await expect(.deadlineExceeded) { _ = try await staleReader.action(action) }

        let moved = try WidgetProjectionContext(scope: f.context.scope, scopeGeneration: .init(rawValue: 2), generations: .init())
        let restored = try f.repository(store, context: moved)
        await expect(.unavailable) { _ = try await restored.read(f.query(context: moved)) }
    }

    func testInvalidationPersistsPlaceholderAndConflictingRetryFails() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let repo = try f.repository(store)
        let first = try f.projection(1)
        _ = try await repo.publish(first, expectedRevision: 0)
        let request = try f.invalidation()
        try await repo.invalidate(request)
        try await repo.invalidate(request)
        let read = try await repo.read(f.query())
        XCTAssertEqual(read.condition, .unavailable)
        XCTAssertTrue(read.applications.isEmpty)
        XCTAssertTrue(read.supportedActions.isEmpty)
        XCTAssertEqual(read.reloadIntent?.requestID, request.requestID)
        await expect(.conflictingIdentity) { try await repo.invalidate(f.invalidation()) }
        await expect(.staleGeneration) { _ = try await repo.action(f.action(first)) }
    }

    func testPinnedAndCurrentProjectionCannotBeRemoved() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let keep = try f.repository(store, permitsRemoval: false)
        let first = try f.projection(1)
        let next = try f.projection(2)
        _ = try await keep.publish(first, expectedRevision: 0)
        _ = try await keep.publish(next, expectedRevision: 1)
        await expect(.staleGeneration) {
            try await keep.removeObsolete(next.identity, context: f.context, deadline: f.storage.deadline)
        }
        await expect(.userRejected) {
            try await keep.removeObsolete(first.identity, context: f.context, deadline: f.storage.deadline)
        }
        let held = try await store.read(owner: .widgets, key: .widget(first.identity), scope: f.context.scope,
            generations: f.context.generations)
        XCTAssertEqual(held, .widgetProjection(first))
        let release = try f.repository(store, permitsRemoval: true)
        try await release.removeObsolete(first.identity, context: f.context, deadline: f.storage.deadline)
        let deleted = try await store.read(owner: .widgets, key: .widget(first.identity), scope: f.context.scope,
            generations: f.context.generations)
        XCTAssertNil(deleted)
        let current = try await release.read(f.query())
        XCTAssertEqual(current, next)
    }

    func testPrivateIconRequiresExactProtectedInputWithoutPublishingBytes() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let operation = f.storage.newOperation()
        let bytes = Data("private.original.icon.fixture".utf8)
        let (_, file) = try await f.storage.place(bytes, operation: operation)
        let input = try WidgetBridgeRepository.InputFile(file: file, authority:
            .init(rootID: f.storage.rootID, owner: file.owner, operation: file.operation, scope: file.scope,
                generations: file.generations, allowedActions: [.read], deadline: f.storage.deadline))
        let store = try await f.storage.open()
        let repo = try f.repository(store, input: { _, _ in input })
        let icon = try WidgetIconReference(digest: file.digest, pixelWidth: 48, pixelHeight: 48)
        let first = try f.projection(1, icon: icon)
        _ = try await repo.publish(first, expectedRevision: 0)
        let wrong = try WidgetIconReference(digest: SHA256Digest(bytes: Data(repeating: 12, count: 32)),
            pixelWidth: 48, pixelHeight: 48)
        await expect(.staleGeneration) {
            _ = try await repo.publish(f.projection(2, icon: wrong), expectedRevision: 1)
        }
        let read = try await repo.read(f.query())
        XCTAssertEqual(read.applications.first?.icon, icon)
        XCTAssertFalse(String(reflecting: read).contains("private.original.icon.fixture"))
        XCTAssertFalse(String(reflecting: read.applications).contains("example.private-"))
        let current = WidgetBridgeRepository.Current(context: f.context, installedRevisions: f.revisions,
            deadline: f.storage.deadline)
        for text in [String(describing: current), String(reflecting: current)] {
            XCTAssertFalse(text.contains(f.application.rawValue.uuidString))
        }

    }

    func testSaveFailureKeepsLastGoodAndLostReplyReconcilesAfterReopen() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let seed = try await f.storage.open()
        let first = try f.projection(1)
        _ = try await f.repository(seed).publish(first, expectedRevision: 0)
        try await seed.close()

        let failing = try await f.storage.open(fault: .saveFailedBeforeCommit)
        let successor = try f.projection(2)
        await expect(.persistenceFailure) {
            _ = try await f.repository(failing).publish(successor, expectedRevision: 1)
        }
        try await failing.close()
        let lost = try await f.storage.open(fault: .unknownAfterSave)
        let repo = try f.repository(lost)
        let old = try await repo.read(f.query())
        XCTAssertEqual(old, first)
        await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await repo.publish(successor, expectedRevision: 1)
        }
        try await lost.close()

        let reopened = try await f.storage.open()
        let recovery = try f.repository(reopened)
        let read = try await recovery.read(f.query())
        XCTAssertEqual(read, successor)
        let duplicate = try await recovery.publish(successor, expectedRevision: 1)
        XCTAssertEqual(duplicate.rawValue, 2)
        try await reopened.close()
    }

    func testStaleInstalledRevisionAndCancellationCannotCommit() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let snapshot = try f.projection(1)
        let stale = try f.repository(store, applicationRevision: .init(rawValue: 2))
        await expect(.staleGeneration) { _ = try await stale.publish(snapshot, expectedRevision: 0) }
        let cancelled = try f.repository(store, current: { request in
            withUnsafeCurrentTask { $0?.cancel() }
            return .init(context: request, installedRevisions: f.revisions, deadline: f.storage.deadline)
        })
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task { try await cancelled.publish(snapshot, expectedRevision: 0) }.value
        }
        let actual = try await f.repository(store).publish(snapshot, expectedRevision: 0)
        XCTAssertEqual(actual.rawValue, 1)
    }

    func testOriginalJournalHoldsSurviveReadAcknowledgmentAndRefusal() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let opening = try await f.storage.open()
        let held = try await f.seedInput(in: opening)
        try await opening.close()

        let store = try await f.storage.open()
        let recovery = try f.recovery(store)
        let repo = try f.repository(store, discovery: recovery)
        let journal = OperationJournalStore(store: store, schema: f.storage.schema)
        let view = try await recovery.beginRecovery(f.recoveryRequest)
        let request = try RecoveryInventoryRequest(query: .init(view: view, target: .outbox(held.resource.key.partition)))
        let page = try await repo.inputObligations(request)
        XCTAssertEqual(page.holds, [held])
        XCTAssertTrue(page.unknownLegacy.isEmpty)
        guard case .complete(let terminal) = page.end else { return XCTFail("Missing terminal coverage") }
        XCTAssertEqual(terminal.query, request.query)
        XCTAssertEqual(terminal.scannedCount, 1)
        await recovery.endRecovery(view)

        let replay = CommittedEventReplayRequest(operationID: held.operation.operationID, owner: held.owner,
            scope: held.scope, generations: held.generations, after: .init(rawValue: 0))
        guard case .events(let events) = try await CommittedEventOutbox(journal: journal).replay(replay),
              let event = events.events.first else { return XCTFail("Missing exact event") }
        _ = try await journal.acknowledgeConsumerEvent(event, request: replay, consumer: .widgetProjection)
        let laterView = try await recovery.beginRecovery(f.recoveryRequest)
        let later = try RecoveryInventoryRequest(query: .init(view: laterView, target: .outbox(held.resource.key.partition)))
        let heldAfterRead = try await repo.inputObligations(later)
        XCTAssertEqual(heldAfterRead.holds.first?.delivery, .eventAcknowledged)
        let requestToRemove = try RecoveryHoldResolutionRequest(owner: .artifacts, resource: held.resource,
            subject: .event(operation: held.operation, revision: held.eventRevision, consumer: .widgetProjection),
            expectedStoreRevision: laterView.revision, resolutionAttemptID: UUID())
        await expect(.unavailable) {
            _ = try await recovery.resolveHold(.init(request: requestToRemove, approvingOwner: .artifacts))
        }
        let unchanged = try await repo.inputObligations(later)
        XCTAssertEqual(unchanged.holds, heldAfterRead.holds)
        await recovery.endRecovery(laterView)
    }

    func testLegacyInputEventKeepsCoverageIncompleteAfterReopening() async throws {
        let f = try WidgetOwnerFixture()
        defer { f.storage.cleanup() }
        let opening = try await f.storage.open()
        let old = try await f.seedInput(in: opening, legacy: true)
        try await opening.close()
        let store = try await f.storage.open()
        let recovery = try f.recovery(store)
        let repo = try f.repository(store, discovery: recovery)
        let view = try await recovery.beginRecovery(f.recoveryRequest)
        let page = try await repo.inputObligations(.init(query: .init(view: view, target: .outbox(old.resource.key.partition))))
        XCTAssertTrue(page.holds.isEmpty)
        XCTAssertEqual(page.unknownLegacy.map(\.eventRevision), [old.eventRevision])
        await recovery.endRecovery(view)
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable,
                        file: StaticString = #filePath, line: UInt = #line, _ perform: () async throws -> Void) async {
        do {
            try await perform()
            XCTFail("Expected failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
        } catch {
            XCTFail("Unexpected failure type", file: file, line: line)
        }
    }
}

private struct WidgetOwnerFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let context: WidgetProjectionContext
    let application = InstalledAppID(UUID())
    let key = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init("example.private-byStore-widget"))
    let revision: InstalledApplicationRevision
    let wall = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        storage = try ArtifactRepositoryFixture()
        context = try .init(scope: storage.scope, scopeGeneration: .init(rawValue: 1), generations: storage.generations)
        revision = try .init(rawValue: 1)
    }

    var revisions: [InstalledAppID: InstalledApplicationRevision] { [application: revision] }
    var recoveryRequest: ResourceRecoveryRequest { .init(installationID: storage.installation, deadline: storage.deadline) }

    func accountContext() throws -> WidgetProjectionContext {
        try .init(scope: .init(installationID: storage.installation, accountID: .init(UUID())),
            scopeGeneration: .init(rawValue: 1), generations: .init(account: .init(rawValue: 1)))
    }

    func projection(_ version: UInt64, context: WidgetProjectionContext? = nil, name: String = "example.private-name",
                    icon: WidgetIconReference? = nil) throws -> WidgetProjection {
        let app = try WidgetApplicationSnapshot(installedApplicationID: application, key: key,
            revision: revision, displayName: .init(name), icon: icon, expiresAt: wall.addingTimeInterval(3600),
            activity: .active, updateStatus: .unknown)
        return try .init(identity: .init(revision: .init(rawValue: version), schemaVersion: WidgetProjection.currentSchemaVersion),
            context: context ?? self.context, generatedAt: wall, expiresAt: wall.addingTimeInterval(600), condition: .current,
            applications: [app], operations: [], refresh: .init(schedulingState: .notScheduled), supportedActions: [.openApplication])
    }

    func query(context: WidgetProjectionContext? = nil, minimum: UInt64? = nil,
               freshness: WidgetFreshnessRequirement = .allowStaleDisplay) throws -> WidgetQuery {
        try .init(requestID: .init(UUID()), context: context ?? self.context, kind: .activeApplications,
            instance: .init(rawValue: UUID()), minimumRevision: minimum.map(ProjectionRevision.init(rawValue:)),
            freshnessRequirement: freshness, deadline: storage.deadline)
    }

    func action(_ projection: WidgetProjection) throws -> WidgetAction {
        try .init(nonce: .init(id: UUID()), kind: .openApplication, selection: .installedApplication(application),
            context: projection.context, projectionIdentity: projection.identity, expiresAt: projection.expiresAt,
            deadline: storage.deadline)
    }

    func invalidation() throws -> ProjectionInvalidation {
        try .init(requestID: .init(UUID()), context: context, expectedRevision: .init(rawValue: 1),
            reason: .contentChanged, deadline: storage.deadline)
    }

    func recovery(_ store: PrivateStore) throws -> ResourceRecoveryStore {
        try .init(store: store, schema: storage.schema, clock: storage.clock)
    }

    func repository(_ store: PrivateStore, context: WidgetProjectionContext? = nil, now: Date? = nil,
                    applicationRevision: InstalledApplicationRevision? = nil, permitsRemoval: Bool = false,
                    discovery: ResourceRecoveryStore? = nil,
                    current: (@Sendable (WidgetProjectionContext) async throws -> WidgetBridgeRepository.Current)? = nil,
                    input: @escaping @Sendable (WidgetIconReference, WidgetProjectionContext) async throws
                        -> WidgetBridgeRepository.InputFile = { _, _ in throw WidgetOwnerProbeError.unexpected }) throws
        -> WidgetBridgeRepository {
        let bound = context ?? self.context
        return try .init(installationID: storage.installation, schema: storage.schema, store: store, files: storage.files,
            discovery: discovery ?? recovery(store), clock: storage.clock, wallClock: { now ?? wall },
            current: current ?? { _ in
                .init(context: bound, installedRevisions: [application: applicationRevision ?? revision], deadline: storage.deadline)
            }, readInput: input, permitsRemoval: { _, _ in permitsRemoval })
    }

    func seedInput(in store: PrivateStore, legacy: Bool = false) async throws -> RecoveryOutboxHold {
        let operation = storage.newOperation()
        let ownerContext = try FrozenContext(operationID: operation.operationID, scope: storage.scope,
            configurationRevision: .init(rawValue: 1), generations: storage.generations,
            deadline: .init(instant: wall), interactionPolicy: .foreground)
        let digest = try SHA256Digest(bytes: Data(repeating: 123, count: 32))
        let plan = try OperationPlan(kind: .install, context: ownerContext, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: digest), deadline: storage.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        let admission = OperationPlanAdmissionEvidence(requestID: plan.requestID, version: plan.version,
            disposition: .accepted, at: storage.clock.now())
        let transition = OperationEvent(operationID: operation.operationID, attemptID: operation.attemptID,
            expectedRevision: initial.revision, payload: .transition(to: .queued, evidence: .planAdmitted(admission)))
        let queued = try OperationReducer().reduce(initial, transition)
        let committed = try CommittedOperationEvent(before: initial, event: transition, committedSnapshot: queued)
        let (_, file) = try await storage.place(Data("example.private-widget-input".utf8), operation: operation)
        let partition = try RecoveryPartition(family: .artifactFiles, scope: storage.scope, storage: .files(rootID: file.rootID))
        let resource = try RecoveryResource(partition: partition, reference: .file(file))
        let hold = try XCTUnwrap(WidgetBridgeRepository.inputHolds(for: committed, scope: storage.scope, resources: [resource]).first)
        let journal = OperationJournalStore(store: store, schema: storage.schema)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let command = JournalCommand.transition(before: initial, event: transition, committedSnapshot: queued)
        if legacy {
            _ = try await journal.journal(command, owner: .appManagement)
        } else {
            _ = try await journal.journal(command, owner: .appManagement,
                recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([hold])))
        }
        return hold
    }
}

private enum WidgetOwnerProbeError: Error { case unexpected }
