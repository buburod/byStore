@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTNTF0002Tests: XCTestCase {
    func testOmittedScheduleItemCannotAcknowledgeACommittedEvent() throws {
        let source = SourceID(UUID())
        let app = SourceAppID(UUID())
        let installation = InstallationID(UUID())
        let context = try NotificationContext(scope: Scope(installationID: installation, sourceID: source),
            generations: .init(), sourceGeneration: .init(rawValue: 1), notificationGeneration: .init(rawValue: 2))
        let revision = CatalogRevision(sourceID: source, revision: 3, sourceGeneration: .init(rawValue: 1),
            corpusDigest: try SHA256Digest(bytes: Data(repeating: 1, count: 32)))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
        let key = RequestID(UUID())
        let auth = try AuthorizationRequest(requestID: key, context: context, deadline: deadline)
        let grant = try AuthorizationObservation(requestID: key, context: context, status: .authorized,
            permissions: [.alert], observedAt: .init(uptimeNanoseconds: 1),
            evidence: .init(level: .independentlyObserved))
        let subject = NotificationSubjectReference.catalogApplication(sourceID: source, applicationID: app, revision: revision)
        let request = try NotificationRequest(id: .init(installationID: installation, subjectID: subject.identifier,
            kind: .init("catalogUpdate"), eventGeneration: context.notificationGeneration),
            idempotencyKey: key, context: context, subject: subject, kind: .catalogUpdate, copy: .catalogUpdate,
            routingIntent: .catalogApplication(app),
            schedule: .init(fireAt: Date(timeIntervalSince1970: 1), expiresAt: Date(timeIntervalSince1970: 10)),
            deadline: deadline)
        let event = try NotificationEvent(idempotencyKey: key, context: context,
            committedEvent: .catalog(sourceID: source, applicationID: app, revision: revision),
            authorizationRequest: auth, authorization: grant, requests: [request])
        let incomplete = try NotificationScheduleReceipt(context: context, requestID: key,
            expectedNotificationIDs: [], items: [])
        XCTAssertThrowsError(try incomplete.validate(for: event)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }
}

extension BSTNTF0002Tests {
    func testUpdateDeltaUsesExactVersionAndOptionalBuild() throws {
        let f = try CatalogNotificationFixture()
        let previous = try f.snapshot(1, updates: [f.release(1, version: "2.0", build: nil)])
        let same = try f.snapshot(2, updates: [f.release(2, version: "2.0", build: nil)])
        let sameDelta = try UpdateAndNewsNotifications.compare(previous: previous, current: same)
        XCTAssertEqual(sameDelta.availableUpdates, 1)
        XCTAssertTrue(sameDelta.changes.isEmpty)

        for (version, build) in [("2.0", "7"), ("2.1", "7")] {
            let changed = try f.snapshot(3, updates: [f.release(3, version: version, build: build)])
            let delta = try UpdateAndNewsNotifications.compare(previous: previous, current: changed)
            XCTAssertEqual(delta.changes.map(\.kind), [.catalogUpdate])
            XCTAssertEqual(delta.changes.first?.id.subjectID, .sourceApplication(f.app))
        }
        let noEligibleOffer = try f.snapshot(3)
        XCTAssertEqual(try UpdateAndNewsNotifications.compare(previous: previous, current: noEligibleOffer).availableUpdates, 0)
        XCTAssertEqual(try UpdateAndNewsNotifications.compare(previous: nil, current: same).changes.count, 1)
    }

    func testNewsUsesFreshSourceScopedArticleIdentityAndRetainsSilentPolicy() throws {
        let f = try CatalogNotificationFixture()
        let previous = try f.snapshot(1, news: [f.article("mentioned-before", announces: false)])
        let news = try [f.article("mentioned-before"), f.article("silent-new", announces: false),
                        f.article("linked-new", linked: true), f.article("unlinked-new")]
        let current = try f.snapshot(2, updates: [f.release(2, version: "2.0", build: "7")], news: news)
        let changes = try UpdateAndNewsNotifications.compare(previous: previous, current: current).changes
        XCTAssertEqual(changes.map(\.kind), [.catalogUpdate, .catalogNews, .catalogNews])
        XCTAssertEqual(Set(changes.map(\.id)).count, 3)
        XCTAssertEqual(Set(changes.map(\.key)).count, 3)
        for change in changes.dropFirst() {
            guard case .catalogNews(let owner, _) = change.id.subjectID else { return XCTFail("Expected news identity") }
            XCTAssertEqual(owner, f.source)
            for value in [String(describing: change), String(reflecting: change)] {
                XCTAssertFalse(value.contains("unlinked-new"))
                XCTAssertFalse(value.contains(f.source.rawValue.uuidString))
            }
        }
        let reversed = try f.snapshot(2, updates: [f.release(2, version: "2.0", build: "7")], news: Array(news.reversed()))
        XCTAssertEqual(try UpdateAndNewsNotifications.compare(previous: previous, current: reversed).changes, changes)
        XCTAssertTrue(try UpdateAndNewsNotifications.compare(previous: current, current: current).changes.isEmpty)
    }

    func testNewUpdateCannotReuseThePreviousEventGeneration() throws {
        let f = try CatalogNotificationFixture()
        let previous = try f.snapshot(1, updates: [f.release(1, version: "2.0", build: "7")], generation: 4)
        let current = try f.snapshot(2, updates: [f.release(2, version: "2.1", build: "7")])
        XCTAssertThrowsError(try UpdateAndNewsNotifications.compare(previous: previous, current: current)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testMalformedAndStaleSnapshotsAreRejectedBeforeAdmission() throws {
        let f = try CatalogNotificationFixture()
        let other = try CatalogNotificationFixture()
        let identical = try f.article("DUPLICATE-PRIVATE-NEWS")
        XCTAssertThrowsError(try f.snapshot(2, news: [identical, identical])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            XCTAssertFalse(String(reflecting: $0).contains("DUPLICATE-PRIVATE-NEWS"))
        }
        XCTAssertThrowsError(try f.snapshot(2, updates: [f.release(1, version: "1.0", build: nil)])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let prior = try other.snapshot(1)
        let current = try f.snapshot(2)
        XCTAssertThrowsError(try UpdateAndNewsNotifications.compare(previous: prior, current: current)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try UpdateAndNewsNotifications.compare(previous: current, current: f.snapshot(1))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testDeniedCurrentPermissionDoesNotPromptOrSubmit() async throws {
        let f = try CatalogNotificationFixture()
        let port = CatalogNotificationProbe(status: .denied)
        let result = try await f.workflow(port).apply(f.change(), schedule: f.schedule, deadline: f.deadline)
        guard case .receipt(let receipt) = result else { return XCTFail("Expected denied receipt") }
        XCTAssertEqual(receipt.items.first?.outcome, .notAuthorized)
        XCTAssertEqual(receipt.items.first?.delivery, .unobserved)
        let auth = await port.authorizationRequests
        XCTAssertEqual(auth.map(\.mode), [.observeCurrent])
        XCTAssertEqual(auth.map(\.interactionPolicy), [.backgroundReadOnly])
        let applied = await port.events
        XCTAssertTrue(applied.isEmpty)
    }

    func testExactReplayUsesStableScheduleKeysAndLeavesDeliveryUnobserved() async throws {
        let f = try CatalogNotificationFixture()
        let port = CatalogNotificationProbe(status: .provisional)
        let service = try f.workflow(port)
        let change = try f.change()
        for _ in 0..<2 {
            let result = try await service.apply(change, schedule: f.schedule, deadline: f.deadline)
            guard case .receipt(let receipt) = result else { return XCTFail("Expected scheduled receipt") }
            XCTAssertEqual(receipt.items.first?.outcome, .scheduled(.init(level: .serviceAcknowledged)))
            XCTAssertEqual(receipt.items.first?.delivery, .unobserved)
        }
        let events = await port.events
        XCTAssertEqual(events.map(\.idempotencyKey), [change.key, change.key])
        XCTAssertEqual(events.flatMap(\.requests).map(\.id), [change.id, change.id])
        let scheduled = await port.scheduled
        XCTAssertEqual(scheduled, [change.id])
        XCTAssertEqual(events.first?.requests.first?.routingIntent, .none as NotificationRoutingIntent)
    }

    func testCatalogOrGrantChangingDuringObservationStopsBeforeSubmit() async throws {
        let f = try CatalogNotificationFixture()
        let port = CatalogNotificationProbe()
        let catalog = try f.observation(2)
        let replaced = try f.observation(3)
        let workflow = UpdateAndNewsNotifications(notifications: port, clock: ArtifactRepositoryClock(),
            wallClock: { f.wall }, readCurrent: { _, _ in
                let queried = await port.authorizationRequests
                return (f.context, queried.isEmpty ? catalog : replaced)
            })
        await expect(.staleGeneration) {
            _ = try await workflow.apply(f.change(), schedule: f.schedule, deadline: f.deadline)
        }
        let oldGrant = CatalogNotificationProbe(observedAt: .init(uptimeNanoseconds: 9))
        await expect(.staleGeneration) {
            _ = try await f.workflow(oldGrant).apply(f.change(), schedule: f.schedule, deadline: f.deadline)
        }
        let first = await port.events
        let replayed = await oldGrant.events
        XCTAssertTrue(first.isEmpty)
        XCTAssertTrue(replayed.isEmpty)
    }

    func testCancellationDeadlineAndReadFailureDoNotDispatch() async throws {
        let f = try CatalogNotificationFixture()
        let port = CatalogNotificationProbe()
        let workflow = try f.workflow(port)
        await expect(.deadlineExceeded) {
            _ = try await workflow.apply(f.change(), schedule: f.schedule,
                deadline: .init(instant: .init(uptimeNanoseconds: 10)))
        }
        let cancelled = UpdateAndNewsNotifications(notifications: port, clock: ArtifactRepositoryClock(),
            wallClock: { f.wall }, readCurrent: { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return (f.context, try f.observation(2))
            })
        let task = Task {
            try await cancelled.apply(f.change(), schedule: f.schedule, deadline: f.deadline)
        }
        await expect(.cancelled) { _ = try await task.value }
        let unavailable = UpdateAndNewsNotifications(notifications: port, clock: ArtifactRepositoryClock(),
            wallClock: { f.wall }, readCurrent: { _, _ in
                throw NSError(domain: "PRIVATE-CATALOG-STORAGE-DIAGNOSTIC", code: 57)
            })
        await expect(.backendFailure) {
            _ = try await unavailable.apply(f.change(), schedule: f.schedule, deadline: f.deadline)
        }
        let auth = await port.authorizationRequests
        let effects = await port.events
        XCTAssertTrue(auth.isEmpty)
        XCTAssertTrue(effects.isEmpty)
    }

    func testUnknownReceiptAndMissingReceiptKeepOriginalReplayIdentity() async throws {
        let f = try CatalogNotificationFixture()
        for behavior in [CatalogNotificationProbe.Response.unknown, .omitItem, .throwAfterSubmit] {
            let port = CatalogNotificationProbe(response: behavior)
            let change = try f.change()
            let result = try await f.workflow(port).apply(change, schedule: f.schedule, deadline: f.deadline)
            guard case .reconciliationRequired(let original, let receipt, let failure) = result else {
                return XCTFail("Expected reconciliation")
            }
            XCTAssertEqual(original, change)
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(receipt?.hasUnknownOutcome ?? false, behavior == .unknown)
            let events = await port.events
            XCTAssertEqual(events.map(\.idempotencyKey), [change.key])
            XCTAssertFalse(String(reflecting: result).contains(f.source.rawValue.uuidString))
        }
    }

    func testNewsSubjectAndExactScheduleRoundTripThroughM17() async throws {
        let storage = try ArtifactRepositoryFixture()
        defer { storage.cleanup() }
        let f = try CatalogNotificationFixture(installation: storage.installation)
        let probe = CatalogNotificationProbe()
        let news = try [f.article("one-private-article"), f.article("second-private-article", linked: true)]
        let snapshot = try f.snapshot(2, news: news)
        let changes = try UpdateAndNewsNotifications.compare(previous: nil, current: snapshot).changes
        let workflow = try f.workflow(probe)
        for change in changes {
            _ = try await workflow.apply(change, schedule: f.schedule, deadline: f.deadline)
        }
        let events = await probe.events
        let event = try XCTUnwrap(events.first)
        let projection = try NotificationProjection(idempotencyKey: event.idempotencyKey, context: f.context,
            revision: .init(rawValue: 1), authorizationRequest: event.authorizationRequest,
            authorization: event.authorization, requests: events.flatMap(\.requests), deadline: f.deadline)
        let store = try await storage.open()
        let repo = try f.repository(store, storage)
        let expected = try await store.revision(for: f.context.scope, generations: f.context.generations)
        let receipt = try await repo.write(projection, replacing: nil, expected: expected,
            operation: storage.newOperation(), batchID: UUID())
        XCTAssertEqual(receipt.certainty, .confirmed)
        try await store.close()

        let reopened = try await storage.open()
        let lastGood = try await f.repository(reopened, storage).retained(event.idempotencyKey,
            context: f.context, deadline: f.deadline)
        XCTAssertEqual(lastGood?.requests, projection.requests)
        XCTAssertEqual(lastGood?.requests.map(\.id), changes.map(\.id))
        XCTAssertFalse(String(reflecting: lastGood).contains("one-private-article"))
        try await reopened.close()
    }

    private func expect(_ code: FailureCode, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE-CATALOG-STORAGE-DIAGNOSTIC"), file: file, line: line)
        }
    }
}

private struct CatalogNotificationFixture: Sendable {
    let source = SourceID(UUID())
    let app = SourceAppID(UUID())
    let context: NotificationContext
    let bundle = OriginalBundleID("com.fixture.catalog")
    let wall = Date(timeIntervalSince1970: 100)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))

    init(installation: InstallationID = .init(UUID())) throws {
        context = try NotificationContext(scope: Scope(installationID: installation, sourceID: source),
            generations: .init(), sourceGeneration: .init(rawValue: 1), notificationGeneration: .init(rawValue: 4))
    }

    var schedule: NotificationScheduleConstraints {
        get throws { try .init(fireAt: wall, expiresAt: wall.addingTimeInterval(30)) }
    }

    func observation(_ number: UInt64) throws -> CatalogObservation {
        try .init(sourceID: source, lastGoodRevision: revision(number), freshness: .current, lastFailure: nil)
    }

    func snapshot(_ number: UInt64, updates: [ReleaseDescriptor] = [],
                  news: [CatalogSourceNews] = [], generation: UInt64? = nil) throws -> UpdateAndNewsNotifications.Snapshot {
        let bound = try NotificationContext(scope: context.scope, generations: context.generations,
            sourceGeneration: context.sourceGeneration, notificationGeneration: .init(rawValue: generation ?? number + 2))
        return try .init(context: bound, observation: observation(number), installedUpdates: updates, news: news)
    }

    func release(_ number: UInt64, version: String, build: String?) throws -> ReleaseDescriptor {
        let current = try revision(number)
        return try ReleaseDescriptor(id: .init(UUID()), sourceAppID: app,
            sourceApplication: .init(sourceID: source, originalBundleID: bundle), track: .init("stable"),
            version: .init(version), build: build.map { .init($0) }, platform: .init("iOS"),
            descriptorDigest: .init(digest: current.corpusDigest), catalogRevision: current,
            artifactURL: XCTUnwrap(URL(string: "https://example.invalid/App.ipa")),
            contentDigest: nil, expectedByteCount: nil, operatingSystems: .init(), feedOrder: 0)
    }

    func article(_ identifier: String, announces: Bool = true, linked: Bool = false) throws -> CatalogSourceNews {
        try .init(item: .init(identifier: CatalogText(identifier), title: CatalogText("Private article title"),
            body: CatalogText("Private article body")), appBundleID: linked ? bundle : nil,
            artwork: nil, requestsNotification: announces)
    }

    func change() throws -> UpdateAndNewsNotifications.Change {
        let news = try snapshot(2, news: [article("PRIVATE-SOURCE-NEWS-ARTICLE")])
        return try XCTUnwrap(UpdateAndNewsNotifications.compare(previous: nil, current: news).changes.first)
    }

    func workflow(_ port: CatalogNotificationProbe) throws -> UpdateAndNewsNotifications {
        let observation = try observation(2)
        return UpdateAndNewsNotifications(notifications: port, clock: ArtifactRepositoryClock(),
            wallClock: { wall }, readCurrent: { _, _ in (context, observation) })
    }

    func repository(_ store: PrivateStore, _ fixture: ArtifactRepositoryFixture) throws -> NotificationsRepository {
        let discovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        return NotificationsRepository(store: store, schema: fixture.schema, installationID: fixture.installation,
            discovery: discovery, clock: fixture.clock, wallClock: { wall }, current: { _ in context })
    }

    private func revision(_ number: UInt64) throws -> CatalogRevision {
        .init(sourceID: source, revision: number, sourceGeneration: .init(rawValue: 1),
              corpusDigest: try SHA256Digest(bytes: Data(repeating: UInt8(truncatingIfNeeded: number), count: 32)))
    }
}

private actor CatalogNotificationProbe: NotificationsPort {
    enum Response { case normal, unknown, omitItem, throwAfterSubmit }
    let status: NotificationAuthorizationStatus
    let observedAt: MonotonicInstant
    let response: Response
    private(set) var authorizationRequests: [AuthorizationRequest] = []
    private(set) var events: [NotificationEvent] = []
    private(set) var scheduled: Set<NotificationID> = []

    init(status: NotificationAuthorizationStatus = .authorized, response: Response = .normal,
         observedAt: MonotonicInstant = .init(uptimeNanoseconds: 10)) {
        self.status = status
        self.response = response
        self.observedAt = observedAt
    }

    func authorization(_ request: AuthorizationRequest) throws -> AuthorizationObservation {
        authorizationRequests.append(request)
        return try .init(requestID: request.requestID, context: request.context, status: status,
            permissions: status == .denied ? [] : [.alert], observedAt: observedAt,
            evidence: .init(level: .independentlyObserved))
    }

    func apply(_ event: NotificationEvent) throws -> NotificationScheduleReceipt {
        events.append(event)
        if response == .throwAfterSubmit { throw CocoaError(.fileWriteUnknown) }
        if response == .omitItem {
            return try .init(context: event.context, requestID: event.idempotencyKey,
                expectedNotificationIDs: [], items: [])
        }
        let outcome: NotificationScheduleOutcome
        if response == .unknown {
            outcome = .unknown(Failure(classification: .init(domain: .system, code: .unknownOutcome,
                phase: .submitted, retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect)))
        } else {
            scheduled.formUnion(event.requests.map(\.id))
            outcome = .scheduled(.init(level: .serviceAcknowledged))
        }
        return try .init(context: event.context, requestID: event.idempotencyKey,
            expectedNotificationIDs: Set(event.requests.map(\.id)),
            items: event.requests.map { try NotificationScheduleItem(notificationID: $0.id,
                idempotencyKey: $0.idempotencyKey, outcome: outcome) })
    }

    func reconcile(_ desired: NotificationProjection) throws -> NotificationScheduleReceipt {
        throw CocoaError(.featureUnsupported)
    }
    func cancel(_ ids: Set<NotificationID>) throws { throw CocoaError(.featureUnsupported) }
}
