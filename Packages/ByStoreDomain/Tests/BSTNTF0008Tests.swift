import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTNTF0008Tests: XCTestCase {
    func testPublicContractIsSendableRedactedAndKeepsRuntimeValuesOutOfCodable() async throws {
        requireSendable((any NotificationsPort).self)
        requireSendable(NotificationContext.self)
        requireSendable(AuthorizationRequest.self)
        requireSendable(AuthorizationObservation.self)
        requireSendable(NotificationRequest.self)
        requireSendable(NotificationSubjectReference.self)
        requireSendable(NotificationEvent.self)
        requireSendable(NotificationProjection.self)
        requireSendable(NotificationScheduleReceipt.self)
        requireSendable(NotificationInteraction.self)

        let fixture = try Fixture()
        let request = try fixture.request()
        let event = try fixture.event(requests: [request])
        XCTAssertFalse(isCodable(AuthorizationRequest.self))
        XCTAssertFalse(isCodable(AuthorizationObservation.self))
        XCTAssertFalse(isCodable(NotificationRequest.self))
        XCTAssertFalse(isCodable(NotificationEvent.self))
        XCTAssertFalse(isCodable(NotificationProjection.self))
        XCTAssertFalse(isCodable(NotificationInteraction.self))
        XCTAssertFalse(request.debugDescription.contains(fixture.installationID.rawValue.uuidString))
        XCTAssertFalse(event.debugDescription.contains(request.idempotencyKey.rawValue.uuidString))
        XCTAssertFalse(fixture.context.debugDescription.contains(fixture.deviceID.rawValue.uuidString))
        XCTAssertFalse(request.subject.debugDescription.contains(fixture.installedID.rawValue.uuidString))
        XCTAssertFalse(event.committedEvent.debugDescription.contains(fixture.installedID.rawValue.uuidString))
        XCTAssertFalse(AuthorizationRequestMode.requestAfterUserAction(fixture.requestID(14)).debugDescription
            .contains(fixture.requestID(14).rawValue.uuidString))
        XCTAssertFalse(try fixture.receipt(for: [request]).items[0].debugDescription
            .contains(fixture.installedID.rawValue.uuidString))
        XCTAssertFalse(NotificationRoutingIntent.installedApplication(fixture.installedID).debugDescription
            .contains(fixture.installedID.rawValue.uuidString))

        let expectedReceipt = try fixture.receipt(for: [request])
        let fake: any NotificationsPort = SyntheticNotificationsPort(
            authorizationResult: try fixture.authorization(),
            receipt: expectedReceipt
        )
        let authorizationRequest = try fixture.authorizationRequest()
        let authorization = try await fake.authorization(authorizationRequest)
        XCTAssertEqual(authorization, try fixture.authorization())
        let applied = try await fake.apply(event)
        XCTAssertEqual(applied, expectedReceipt)
        let projection = try NotificationProjection(
            idempotencyKey: fixture.requestID(15),
            context: fixture.context,
            revision: ProjectionRevision(rawValue: 1),
            authorizationRequest: authorizationRequest,
            authorization: authorization,
            requests: [request],
            deadline: fixture.deadline
        )
        let reconciled = try await fake.reconcile(projection)
        XCTAssertEqual(reconciled, expectedReceipt)
    }

    func testAuthorizationIsFreshScopedAndCannotPromptHeadlessly() throws {
        let fixture = try Fixture()
        let prompt = try AuthorizationRequest(
            requestID: fixture.requestID(10),
            context: fixture.context,
            deadline: fixture.deadline,
            mode: .requestAfterUserAction(fixture.requestID(11)),
            interactionPolicy: .foreground
        )
        XCTAssertNoThrow(try prompt.validate(currentContext: fixture.context, at: fixture.now))
        XCTAssertThrowsError(try AuthorizationRequest(
            requestID: fixture.requestID(12),
            context: fixture.context,
            deadline: fixture.deadline,
            mode: .requestAfterUserAction(fixture.requestID(13)),
            interactionPolicy: .backgroundReadOnly
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let observation = try fixture.authorization(requestID: prompt.requestID)
        XCTAssertNoThrow(try observation.validate(
            for: prompt,
            currentContext: fixture.context,
            at: fixture.now
        ))
        assertFailure(.staleGeneration) {
            try observation.validate(
                for: prompt,
                currentContext: fixture.otherContext(),
                at: fixture.now
            )
        }
        assertFailure(.deadlineExceeded) {
            try prompt.validate(
                currentContext: fixture.context,
                at: MonotonicInstant(uptimeNanoseconds: prompt.deadline.instant.uptimeNanoseconds)
            )
        }
        XCTAssertThrowsError(try AuthorizationObservation(
            requestID: prompt.requestID,
            context: fixture.context,
            status: .authorized,
            permissions: [.alert],
            observedAt: fixture.now,
            evidence: RedactedEvidence(level: .serviceAcknowledged)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try AuthorizationObservation(
            requestID: prompt.requestID,
            context: fixture.context,
            status: .denied,
            permissions: [.alert],
            observedAt: fixture.now,
            evidence: RedactedEvidence(level: .independentlyObserved)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testAuthorizationPermissionDoesNotClaimSchedulingOrPresentation() throws {
        let fixture = try Fixture()
        let request = try fixture.request()
        let authorized = try fixture.authorization(status: .authorized, permissions: [.alert])
        XCTAssertTrue(request.isAuthorized(by: authorized))
        XCTAssertFalse(request.isAuthorized(by: try fixture.authorization(status: .denied, permissions: [])))
        XCTAssertFalse(request.isAuthorized(by: try fixture.authorization(status: .authorized, permissions: [.badge])))

        let scheduled = try NotificationScheduleItem(
            notificationID: request.id,
            idempotencyKey: request.idempotencyKey,
            outcome: .scheduled(RedactedEvidence(level: .serviceAcknowledged))
        )
        XCTAssertEqual(scheduled.delivery.state, .notObserved)
        XCTAssertThrowsError(try NotificationDeliveryObservation(
            state: .presented,
            evidence: RedactedEvidence(level: .serviceAcknowledged)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertNoThrow(try NotificationDeliveryObservation(
            state: .presented,
            evidence: RedactedEvidence(level: .independentlyObserved)
        ))
    }

    func testNotificationKindsCopyScopeAndGenerationAreValidated() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.request(
            kind: .catalogUpdate,
            copy: .catalogUpdate
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.request(
            kind: .expiration24Hours,
            copy: .expiration6Hours
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        let differentOwnerSubject = try fixture.request(
            kind: .expiration24Hours,
            subject: .installedApplication(fixture.binding(installedID: fixture.installedID(99)))
        )
        XCTAssertThrowsError(try fixture.event(requests: [differentOwnerSubject])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try NotificationContext(
            scope: fixture.scope,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 1)),
            notificationGeneration: NotificationGeneration(rawValue: 0)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let request = try fixture.request()
        assertFailure(.staleGeneration) {
            _ = try request.validate(
                currentContext: fixture.context,
                authorizationRequest: fixture.authorizationRequest(),
                authorization: fixture.authorization(),
                currentNotificationGeneration: NotificationGeneration(rawValue: 4),
                at: fixture.now,
                wallClock: fixture.wallClock
            )
        }
    }

    func testScheduleWindowHonorsDueAndInclusiveExpirationBoundaries() throws {
        let fixture = try Fixture()
        let schedule = fixture.schedule
        XCTAssertEqual(schedule.eligibility(at: fixture.wallClock), .notDue)
        XCTAssertEqual(schedule.eligibility(at: fixture.fireAt), .eligible)
        XCTAssertEqual(schedule.eligibility(at: fixture.expiry), .expired)
        XCTAssertThrowsError(try NotificationScheduleConstraints(
            fireAt: fixture.expiry,
            expiresAt: fixture.fireAt
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let expiredRequest = try fixture.request(schedule: schedule)
        assertFailure(.deadlineExceeded) {
            _ = try expiredRequest.validate(
                currentContext: fixture.context,
                authorizationRequest: fixture.authorizationRequest(),
                authorization: fixture.authorization(),
                currentNotificationGeneration: fixture.context.notificationGeneration,
                at: fixture.now,
                wallClock: fixture.expiry
            )
        }
    }

    func testNotificationEventIsBoundToCommittedOwnerSubjectAndAuthObservation() throws {
        let fixture = try Fixture()
        let request = try fixture.request()
        let event = try fixture.event(requests: [request])
        XCTAssertNoThrow(try event.validate(
            currentContext: fixture.context,
            currentNotificationGeneration: fixture.context.notificationGeneration,
            at: fixture.now,
            wallClock: fixture.wallClock
        ))

        XCTAssertThrowsError(try fixture.event(
            requests: [request, request]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let wrongAuth = try fixture.authorizationRequest(requestID: fixture.requestID(95))
        XCTAssertThrowsError(try NotificationEvent(
            idempotencyKey: fixture.requestID(96),
            context: fixture.context,
            committedEvent: .installedApplication(fixture.binding()),
            authorizationRequest: wrongAuth,
            authorization: fixture.authorization(),
            requests: [request]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testCatalogNotificationsBindSourceRevisionAndGeneration() throws {
        let fixture = try Fixture()
        let sourceID = SourceID(testUUID(70))
        let sourceAppID = SourceAppID(testUUID(71))
        let sourceGeneration = SourceGeneration(rawValue: 5)
        let sourceScope = try Scope(
            installationID: fixture.installationID,
            appID: .catalog(SourceApplicationKey(
                sourceID: sourceID,
                originalBundleID: OriginalBundleID("com.example.catalog")
            )),
            sourceID: sourceID
        )
        let context = try NotificationContext(
            scope: sourceScope,
            generations: ContextGenerations(),
            sourceGeneration: sourceGeneration,
            notificationGeneration: NotificationGeneration(rawValue: 12)
        )
        let revision = CatalogRevision(
            sourceID: sourceID,
            revision: 4,
            sourceGeneration: sourceGeneration,
            corpusDigest: try SHA256Digest(hex: String(repeating: "c", count: 64))
        )
        let subject = NotificationSubjectReference.catalogApplication(
            sourceID: sourceID,
            applicationID: sourceAppID,
            revision: revision
        )
        let request = try NotificationRequest(
            id: NotificationID(
                installationID: fixture.installationID,
                subjectID: .sourceApplication(sourceAppID),
                kind: NotificationKind.catalogUpdate.identifier,
                eventGeneration: context.notificationGeneration
            ),
            idempotencyKey: fixture.requestID(72),
            context: context,
            subject: subject,
            kind: .catalogUpdate,
            copy: .catalogUpdate,
            routingIntent: .catalogApplication(sourceAppID),
            schedule: fixture.schedule,
            deadline: fixture.deadline
        )
        let authorizationRequest = try AuthorizationRequest(
            requestID: fixture.requestID(73),
            context: context,
            deadline: fixture.deadline
        )
        let authorization = try AuthorizationObservation(
            requestID: authorizationRequest.requestID,
            context: context,
            status: .authorized,
            permissions: [.alert],
            observedAt: MonotonicInstant(uptimeNanoseconds: 10),
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        let event = try NotificationEvent(
            idempotencyKey: fixture.requestID(74),
            context: context,
            committedEvent: .catalog(sourceID: sourceID, applicationID: sourceAppID, revision: revision),
            authorizationRequest: authorizationRequest,
            authorization: authorization,
            requests: [request]
        )
        XCTAssertNoThrow(try event.validate(
            currentContext: context,
            currentNotificationGeneration: context.notificationGeneration,
            at: fixture.now,
            wallClock: fixture.wallClock
        ))

        let staleContext = try NotificationContext(
            scope: sourceScope,
            generations: ContextGenerations(),
            sourceGeneration: SourceGeneration(rawValue: 6),
            notificationGeneration: context.notificationGeneration
        )
        assertFailure(.staleGeneration) {
            _ = try request.validate(
                currentContext: staleContext,
                authorizationRequest: authorizationRequest,
                authorization: authorization,
                currentNotificationGeneration: context.notificationGeneration,
                at: fixture.now,
                wallClock: fixture.wallClock
            )
        }
    }

    func testOperationNotificationsRequireMatchingCommittedAttemptAndOutcome() throws {
        let fixture = try Fixture()
        let operationID = fixture.operationID(40)
        let identity = OperationIdentity(
            operationID: operationID,
            attemptID: fixture.attemptID(41),
            requestID: fixture.requestID(42)
        )
        let request = try fixture.request(
            kind: .operationSucceeded,
            copy: .operationSucceeded,
            subject: .operation(identity),
            routingIntent: .operationDetails(operationID)
        )
        let event = try NotificationEvent(
            idempotencyKey: fixture.requestID(43),
            context: fixture.context,
            committedEvent: .operation(
                identity: identity,
                kind: .jit,
                outcome: .succeeded,
                receipt: fixture.commitReceipt(operationID: operationID, attemptID: identity.attemptID)
            ),
            authorizationRequest: fixture.authorizationRequest(),
            authorization: fixture.authorization(),
            requests: [request]
        )
        XCTAssertNoThrow(try event.validate(
            currentContext: fixture.context,
            currentNotificationGeneration: fixture.context.notificationGeneration,
            at: fixture.now,
            wallClock: fixture.wallClock
        ))

        XCTAssertThrowsError(try NotificationEvent(
            idempotencyKey: fixture.requestID(44),
            context: fixture.context,
            committedEvent: .operation(
                identity: identity,
                kind: .jit,
                outcome: .failed,
                receipt: fixture.commitReceipt(operationID: operationID, attemptID: identity.attemptID)
            ),
            authorizationRequest: fixture.authorizationRequest(),
            authorization: fixture.authorization(),
            requests: [request]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let wrongReceipt = try fixture.commitReceipt(operationID: fixture.operationID(45), attemptID: identity.attemptID)
        XCTAssertThrowsError(try NotificationEvent(
            idempotencyKey: fixture.requestID(46),
            context: fixture.context,
            committedEvent: .operation(
                identity: identity,
                kind: .jit,
                outcome: .succeeded,
                receipt: wrongReceipt
            ),
            authorizationRequest: fixture.authorizationRequest(),
            authorization: fixture.authorization(),
            requests: [request]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testProjectionRejectsDuplicateIDsAndStaleRevisionButAllowsEmptyRevoke() throws {
        let fixture = try Fixture()
        let request = try fixture.request()
        XCTAssertThrowsError(try NotificationProjection(
            idempotencyKey: fixture.requestID(50),
            context: fixture.context,
            revision: ProjectionRevision(rawValue: 2),
            authorizationRequest: fixture.authorizationRequest(),
            authorization: fixture.authorization(),
            requests: [request, request],
            deadline: fixture.deadline
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let projection = try NotificationProjection(
            idempotencyKey: fixture.requestID(51),
            context: fixture.context,
            revision: ProjectionRevision(rawValue: 2),
            authorizationRequest: fixture.authorizationRequest(),
            authorization: fixture.authorization(),
            requests: [],
            deadline: fixture.deadline
        )
        XCTAssertNoThrow(try projection.validate(
            currentContext: fixture.context,
            currentRevision: ProjectionRevision(rawValue: 2),
            currentNotificationGeneration: fixture.context.notificationGeneration,
            at: fixture.now,
            wallClock: fixture.wallClock
        ))
        assertFailure(.staleGeneration) {
            try projection.validate(
                currentContext: fixture.context,
                currentRevision: ProjectionRevision(rawValue: 3),
                currentNotificationGeneration: fixture.context.notificationGeneration,
                at: fixture.now,
                wallClock: fixture.wallClock
            )
        }
    }

    func testReceiptsAreExactAndKeepUnknownDistinctFromAcknowledgedScheduling() throws {
        let fixture = try Fixture()
        let request = try fixture.request()
        let receipt = try fixture.receipt(for: [request])
        XCTAssertFalse(receipt.hasUnknownOutcome)
        XCTAssertEqual(receipt.items[0].delivery.state, .notObserved)
        XCTAssertThrowsError(try NotificationScheduleReceipt(
            context: fixture.context,
            requestID: fixture.requestID(61),
            expectedNotificationIDs: [],
            items: receipt.items
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let event = try fixture.event(requests: [request])
        let matchingReceipt = try NotificationScheduleReceipt(
            context: fixture.context,
            requestID: event.idempotencyKey,
            expectedNotificationIDs: [request.id],
            items: receipt.items
        )
        XCTAssertNoThrow(try matchingReceipt.validate(for: event))
        assertFailure(.staleGeneration) { try receipt.validate(for: event) }

        let unknown = try NotificationScheduleItem(
            notificationID: request.id,
            idempotencyKey: request.idempotencyKey,
            outcome: .unknown(fixture.failure(.unknownOutcome, certainty: .unknown))
        )
        let uncertainReceipt = try NotificationScheduleReceipt(
            context: fixture.context,
            requestID: fixture.requestID(62),
            expectedNotificationIDs: [request.id],
            items: [unknown]
        )
        XCTAssertTrue(uncertainReceipt.hasUnknownOutcome)
        XCTAssertThrowsError(try NotificationScheduleItem(
            notificationID: request.id,
            idempotencyKey: request.idempotencyKey,
            outcome: .unknown(fixture.failure(.backendFailure, certainty: .confirmed))
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try NotificationScheduleItem(
            notificationID: request.id,
            idempotencyKey: request.idempotencyKey,
            outcome: .scheduled(RedactedEvidence(level: .claim))
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let unverifiedRejectedFailure = fixture.failure(.backendFailure, certainty: .unknown)
        XCTAssertThrowsError(try NotificationScheduleItem(
            notificationID: request.id,
            idempotencyKey: request.idempotencyKey,
            outcome: .rejected(unverifiedRejectedFailure)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let unknownDelivery = NotificationDeliveryObservation.unknown(
            evidence: RedactedEvidence(level: .serviceAcknowledged)
        )
        let deliveredUnknownItem = try NotificationScheduleItem(
            notificationID: request.id,
            idempotencyKey: request.idempotencyKey,
            outcome: .scheduled(RedactedEvidence(level: .serviceAcknowledged)),
            delivery: unknownDelivery
        )
        let unknownDeliveryReceipt = try NotificationScheduleReceipt(
            context: fixture.context,
            requestID: fixture.requestID(63),
            expectedNotificationIDs: [request.id],
            items: [deliveredUnknownItem]
        )
        XCTAssertFalse(unknownDeliveryReceipt.hasUnknownScheduleOutcome)
        XCTAssertTrue(unknownDeliveryReceipt.hasUnknownDeliveryOutcome)
        XCTAssertTrue(unknownDeliveryReceipt.hasUnknownOutcome)
    }

    func testInteractionsAreDeduplicableExpiredAwareAndOnlyReturnNavigation() throws {
        let fixture = try Fixture()
        let request = try fixture.request()
        let identity = NotificationInteractionIdentity(notificationID: request.id, action: .open)
        let first = try NotificationInteraction(
            identity: identity,
            context: fixture.context,
            occurredAt: fixture.now,
            deadline: fixture.deadline
        )
        let duplicate = try NotificationInteraction(
            identity: NotificationInteractionIdentity(notificationID: request.id, action: .open),
            context: fixture.context,
            occurredAt: fixture.now,
            deadline: fixture.deadline
        )
        XCTAssertEqual(first.identity, duplicate.identity)
        assertFailure(.staleGeneration) {
            _ = try first.routingIntent(
                for: request,
                currentContext: fixture.context,
                currentNotificationGeneration: fixture.context.notificationGeneration,
                activeNotificationIDs: [request.id],
                consumedInteractions: [first.identity],
                at: fixture.now,
                wallClock: fixture.fireAt
            )
        }
        XCTAssertEqual(try first.routingIntent(
            for: request,
            currentContext: fixture.context,
            currentNotificationGeneration: fixture.context.notificationGeneration,
            activeNotificationIDs: [request.id],
            at: fixture.now,
            wallClock: fixture.fireAt
        ), .installedApplication(fixture.installedID))

        let dismiss = try NotificationInteraction(
            identity: NotificationInteractionIdentity(notificationID: request.id, action: .dismiss),
            context: fixture.context,
            occurredAt: fixture.now,
            deadline: fixture.deadline
        )
        XCTAssertEqual(try dismiss.routingIntent(
            for: request,
            currentContext: fixture.context,
            currentNotificationGeneration: fixture.context.notificationGeneration,
            activeNotificationIDs: [request.id],
            at: fixture.now,
            wallClock: fixture.fireAt
        ), .none)
        assertFailure(.staleGeneration) {
            _ = try first.routingIntent(
                for: request,
                currentContext: fixture.context,
                currentNotificationGeneration: NotificationGeneration(rawValue: 9),
                activeNotificationIDs: [request.id],
                at: fixture.now,
                wallClock: fixture.fireAt
            )
        }
        assertFailure(.staleGeneration) {
            _ = try first.routingIntent(
                for: request,
                currentContext: fixture.context,
                currentNotificationGeneration: fixture.context.notificationGeneration,
                activeNotificationIDs: [],
                at: fixture.now,
                wallClock: fixture.fireAt
            )
        }
        assertFailure(.deadlineExceeded) {
            _ = try first.routingIntent(
                for: request,
                currentContext: fixture.context,
                currentNotificationGeneration: fixture.context.notificationGeneration,
                activeNotificationIDs: [request.id],
                at: MonotonicInstant(uptimeNanoseconds: fixture.deadline.instant.uptimeNanoseconds),
                wallClock: fixture.fireAt
            )
        }
    }

    func testValidationObservesTaskCancellationAndDoesNotTurnCancelIntoReversal() async throws {
        let fixture = try Fixture()
        let request = try fixture.request()
        let task = Task {
            try request.validate(
                currentContext: fixture.context,
                authorizationRequest: fixture.authorizationRequest(),
                authorization: fixture.authorization(),
                currentNotificationGeneration: fixture.context.notificationGeneration,
                at: fixture.now,
                wallClock: fixture.wallClock
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled notification work must fail validation.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }

        let port = SyntheticNotificationsPort(
            authorizationResult: try fixture.authorization(),
            receipt: try fixture.receipt(for: [request])
        )
        try await port.cancel([request.id])
        try await port.cancel([request.id])
        let cancelled = await port.cancelledIdentifiers()
        XCTAssertEqual(cancelled, [request.id])
    }
}

private struct Fixture {
    let installationID = InstallationID(testUUID(1))
    let deviceID = DeviceID(testUUID(2))
    let installedID = InstalledAppID(testUUID(3))
    let operation = OperationIdentity(
        operationID: OperationID(testUUID(4)),
        attemptID: AttemptID(testUUID(5)),
        requestID: RequestID(testUUID(6))
    )
    let key: InstalledApplicationKey
    let scope: Scope
    let context: NotificationContext
    let now = MonotonicInstant(uptimeNanoseconds: 20)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
    let wallClock = Date(timeIntervalSince1970: 1_000)
    let fireAt = Date(timeIntervalSince1970: 1_010)
    let expiry = Date(timeIntervalSince1970: 1_100)
    let schedule: NotificationScheduleConstraints

    init() throws {
        let key = InstalledApplicationKey(
            deviceID: deviceID,
            effectiveBundleID: EffectiveBundleID("com.example.app")
        )
        let scope = try Scope(
            installationID: installationID,
            deviceID: deviceID,
            appID: .installed(key)
        )
        self.key = key
        self.scope = scope
        self.context = try NotificationContext(
            scope: scope,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 7)),
            notificationGeneration: NotificationGeneration(rawValue: 3)
        )
        self.schedule = try NotificationScheduleConstraints(
            fireAt: Date(timeIntervalSince1970: 1_010),
            expiresAt: Date(timeIntervalSince1970: 1_100)
        )
    }

    func requestID(_ value: UInt32) -> RequestID { RequestID(testUUID(value)) }
    func installedID(_ value: UInt32) -> InstalledAppID { InstalledAppID(testUUID(value)) }
    func operationID(_ value: UInt32) -> OperationID { OperationID(testUUID(value)) }
    func attemptID(_ value: UInt32) -> AttemptID { AttemptID(testUUID(value)) }

    func binding(installedID: InstalledAppID? = nil) throws -> InstalledApplicationRevisionBinding {
        InstalledApplicationRevisionBinding(
            installedApplicationID: installedID ?? self.installedID,
            key: key,
            revision: try InstalledApplicationRevision(rawValue: 2)
        )
    }

    func otherContext() throws -> NotificationContext {
        try NotificationContext(
            scope: scope,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 8)),
            notificationGeneration: NotificationGeneration(rawValue: 3)
        )
    }

    func authorizationRequest(requestID: RequestID? = nil) throws -> AuthorizationRequest {
        try AuthorizationRequest(
            requestID: requestID ?? self.requestID(10),
            context: context,
            deadline: deadline
        )
    }

    func authorization(
        requestID: RequestID? = nil,
        status: NotificationAuthorizationStatus = .authorized,
        permissions: Set<NotificationPermission> = [.alert],
        observedAt: MonotonicInstant? = nil
    ) throws -> AuthorizationObservation {
        try AuthorizationObservation(
            requestID: requestID ?? self.requestID(10),
            context: context,
            status: status,
            permissions: permissions,
            observedAt: observedAt ?? MonotonicInstant(uptimeNanoseconds: 10),
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
    }

    func request(
        kind: NotificationKind = .expiration24Hours,
        copy: NotificationCopy = .expiration24Hours,
        subject: NotificationSubjectReference? = nil,
        routingIntent: NotificationRoutingIntent? = nil,
        schedule: NotificationScheduleConstraints? = nil,
        deadline: MonotonicDeadline? = nil,
        idempotencyKey: RequestID? = nil
    ) throws -> NotificationRequest {
        let selectedSubject: NotificationSubjectReference
        if let subject {
            selectedSubject = subject
        } else {
            selectedSubject = .installedApplication(try binding())
        }
        let selectedRoute: NotificationRoutingIntent
        if let routingIntent {
            selectedRoute = routingIntent
        } else {
            switch selectedSubject {
            case .installedApplication(let binding):
                selectedRoute = .installedApplication(binding.installedApplicationID)
            case .catalogApplication(_, let applicationID, _):
                selectedRoute = .catalogApplication(applicationID)
            case .catalogNews:
                selectedRoute = .none
            case .device:
                selectedRoute = .notificationSettings
            case .operation(let identity):
                selectedRoute = .operationDetails(identity.operationID)
            }
        }
        return try NotificationRequest(
            id: NotificationID(
                installationID: installationID,
                subjectID: selectedSubject.identifier,
                kind: kind.identifier,
                eventGeneration: context.notificationGeneration
            ),
            idempotencyKey: idempotencyKey ?? requestID(20),
            context: context,
            subject: selectedSubject,
            kind: kind,
            copy: copy,
            routingIntent: selectedRoute,
            schedule: schedule ?? self.schedule,
            deadline: deadline ?? self.deadline
        )
    }

    func event(requests: [NotificationRequest]) throws -> NotificationEvent {
        try NotificationEvent(
            idempotencyKey: requestID(30),
            context: context,
            committedEvent: .installedApplication(try binding()),
            authorizationRequest: authorizationRequest(),
            authorization: authorization(),
            requests: requests
        )
    }

    func receipt(for requests: [NotificationRequest]) throws -> NotificationScheduleReceipt {
        try NotificationScheduleReceipt(
            context: context,
            requestID: requestID(31),
            expectedNotificationIDs: Set(requests.map(\.id)),
            items: try requests.map {
                try NotificationScheduleItem(
                    notificationID: $0.id,
                    idempotencyKey: $0.idempotencyKey,
                    outcome: .scheduled(RedactedEvidence(level: .serviceAcknowledged))
                )
            }
        )
    }

    func failure(_ code: FailureCode, certainty: EffectCertainty) -> Failure {
        Failure(classification: FailureClassification(
            domain: .system,
            code: code,
            phase: .observing,
            retry: .afterReconciliation,
            effectCertainty: certainty,
            recoveryAction: .reconcileEffect
        ), scope: scope)
    }

    func commitReceipt(operationID: OperationID, attemptID: AttemptID) throws -> OperationCommitReceipt {
        OperationCommitReceipt(
            operationID: operationID,
            attemptID: attemptID,
            planVersion: OperationPlanVersion(
                revision: 1,
                digest: try SHA256Digest(hex: String(repeating: "a", count: 64))
            ),
            observedEffectIDs: [EffectID(testUUID(80))],
            outcomeDigest: try SHA256Digest(hex: String(repeating: "b", count: 64)),
            committedAt: wallClock
        )
    }
}

private actor SyntheticNotificationsPort: NotificationsPort {
    private let authorizationResult: AuthorizationObservation
    private let receipt: NotificationScheduleReceipt
    private var cancelled: Set<NotificationID> = []

    init(authorizationResult: AuthorizationObservation, receipt: NotificationScheduleReceipt) {
        self.authorizationResult = authorizationResult
        self.receipt = receipt
    }

    func authorization(_ request: AuthorizationRequest) async throws -> AuthorizationObservation {
        authorizationResult
    }

    func apply(_ event: NotificationEvent) async throws -> NotificationScheduleReceipt {
        receipt
    }

    func reconcile(_ desired: NotificationProjection) async throws -> NotificationScheduleReceipt {
        receipt
    }

    func cancel(_ ids: Set<NotificationID>) async throws {
        cancelled.formUnion(ids)
    }

    func cancelledIdentifiers() -> Set<NotificationID> { cancelled }
}

private func testUUID(_ value: UInt32) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", value))!
}

private func requireSendable<T: Sendable>(_: T.Type) {}

private func isCodable<T>(_: T.Type) -> Bool {
    T.self is any Codable.Type
}

private func assertFailure(
    _ code: FailureCode,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ expression: () throws -> Void
) {
    XCTAssertThrowsError(try expression(), file: file, line: line) { error in
        XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
    }
}
