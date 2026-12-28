import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTNTF0003Tests: XCTestCase {
    func testServerAcknowledgementNeverReportsTargetSuccess() async throws {
        let f = try JitReportingFixture()
        let port = JitReportingNotificationProbe()
        let workflow = f.workflow(port, current: try f.current(succeeded: true))
        let accepted = try f.observation(.serverAcknowledged(.init(level: .serviceAcknowledged)))
        let awaiting = try await workflow.present(accepted, for: f.request, schedule: f.schedule)
        XCTAssertEqual(awaiting.state, .serverAcknowledged)
        XCTAssertEqual(awaiting.presentation, .foregroundToast)

        let unverifiedTarget = try f.observation(.failed(f.error(.unavailable, certainty: .unavailable)))
        let failed = try await workflow.present(unverifiedTarget, for: f.request, schedule: f.schedule)
        XCTAssertEqual(failed.state, .failed(.unavailable))
        let queries = await port.queries
        let events = await port.events
        XCTAssertTrue(queries.isEmpty)
        XCTAssertTrue(events.isEmpty)
    }

    func testDirectAttachmentAndUnobservedTargetHaveDistinctPresentation() async throws {
        let f = try JitReportingFixture(direct: true)
        let port = JitReportingNotificationProbe()
        let workflow = f.workflow(port, current: try f.current())
        let missing = try await workflow.present(f.observation(.notObserved), for: f.request, schedule: f.schedule)
        XCTAssertEqual(missing.state, .notObserved)
        XCTAssertEqual(missing.presentation, .retained)
        let attached = try f.observation(.attachmentAcknowledged(.init(level: .serviceAcknowledged)))
        let report = try await workflow.present(attached, for: f.request, schedule: f.schedule)
        XCTAssertEqual(report.state, .attachmentAcknowledged)
        XCTAssertEqual(report.presentation, .foregroundToast)
        let events = await port.events
        XCTAssertTrue(events.isEmpty)
    }

    func testIndependentProofAndCommittedAttemptProduceExactNotification() async throws {
        let f = try JitReportingFixture()
        let port = JitReportingNotificationProbe()
        let proof = try f.observation(.independentlyVerified(.init(level: .independentlyObserved)))
        let pending = try await f.workflow(port, current: f.current()).present(proof, for: f.request, schedule: f.schedule)
        XCTAssertEqual(pending.state, .targetVerified)
        XCTAssertEqual(pending.presentation, .foregroundToast)
        let eventsBeforeCommit = await port.events
        XCTAssertTrue(eventsBeforeCommit.isEmpty)

        let committed = try f.current(succeeded: true)
        let workflow = f.workflow(port, current: committed)
        for _ in 0..<2 {
            let report = try await workflow.present(proof, for: f.request, schedule: f.schedule)
            XCTAssertEqual(report.state, .targetVerified)
            XCTAssertEqual(report.revision, committed.operation.revision)
            guard case .notification(let receipt) = report.presentation else { return XCTFail("Expected exact receipt") }
            XCTAssertEqual(receipt.items.first?.delivery, .unobserved)
        }
        let events = await port.events
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0], events[1])
        guard case .operation(let identity, .jit, .succeeded, let receipt) = events[0].committedEvent else {
            return XCTFail("Expected committed JIT operation")
        }
        XCTAssertEqual(identity, f.request.context.operation)
        XCTAssertEqual(receipt, committed.operation.completion)
        XCTAssertEqual(events[0].requests.first?.routingIntent, .operationDetails(identity.operationID))
        let queries = await port.queries
        XCTAssertEqual(queries.map(\.mode), [.observeCurrent, .observeCurrent])
    }

    func testVerifiedTargetWithUnknownCommitStillReportsRecovery() async throws {
        let f = try JitReportingFixture()
        let port = JitReportingNotificationProbe()
        let current = try f.current(recoveryRequired: true)
        let proof = try f.observation(.independentlyVerified(.init(level: .independentlyObserved)))
        let report = try await f.workflow(port, current: current).present(proof, for: f.request, schedule: f.schedule)
        XCTAssertEqual(report.state, .recoveryRequired)
        XCTAssertEqual(report.operation, f.request.context.operation)
        XCTAssertEqual(report.revision, current.operation.revision)
        let events = await port.events
        XCTAssertTrue(events.isEmpty)
    }

    func testUnavailablePermissionFallsBackOnlyInCurrentForeground() async throws {
        let f = try JitReportingFixture()
        let probe = JitReportingNotificationProbe(status: .denied)
        let proof = try f.observation(.independentlyVerified(.init(level: .independentlyObserved)))
        let foreground = try await f.workflow(probe, current: f.current(succeeded: true))
            .present(proof, for: f.request, schedule: f.schedule)
        let background = try await f.workflow(probe, current: f.current(succeeded: true, foreground: false))
            .present(proof, for: f.request, schedule: f.schedule)
        XCTAssertEqual(foreground.presentation, .foregroundToast)
        XCTAssertEqual(background.presentation, .retained)
        let events = await probe.events
        XCTAssertTrue(events.isEmpty)
    }

    func testExpiredOrForeignObservationCannotSchedule() async throws {
        let f = try JitReportingFixture()
        let other = try JitReportingFixture()
        let probe = JitReportingNotificationProbe()
        let workflow = try f.workflow(probe, current: f.current(succeeded: true))
        let proof = JITObservationState.independentlyVerified(.init(level: .independentlyObserved))
        await expect(.staleGeneration) {
            _ = try await workflow.present(other.observation(proof), for: f.request, schedule: f.schedule)
        }
        await expect(.deadlineExceeded) {
            _ = try await workflow.present(f.observation(proof, expiresAt: 10), for: f.request, schedule: f.schedule)
        }
        await expect(.staleGeneration) {
            _ = try await workflow.present(f.observation(proof, observedAt: 11), for: f.request, schedule: f.schedule)
        }
        let queries = await probe.queries
        XCTAssertTrue(queries.isEmpty)
    }

    func testSessionAndAttemptAreRevalidatedAfterPermissionRead() async throws {
        let f = try JitReportingFixture()
        let probe = JitReportingNotificationProbe()
        let exact = try f.current(succeeded: true)
        let replaced = try f.current(succeeded: true, sessionGeneration: 2)
        let workflow = JitSuccessErrorReporting(notifications: probe, clock: JitReportingClock(),
            wallClock: { f.wall }, readCurrent: { _ in
                let prompts = await probe.queries
                return prompts.isEmpty ? exact : replaced
            })
        let proof = try f.observation(.independentlyVerified(.init(level: .independentlyObserved)))
        await expect(.staleGeneration) {
            _ = try await workflow.present(proof, for: f.request, schedule: f.schedule)
        }
        let events = await probe.events
        XCTAssertTrue(events.isEmpty)
        let foreign = try f.current(succeeded: true, attempt: .init(UUID()))
        await expect(.staleGeneration) {
            _ = try await f.workflow(probe, current: foreign).present(proof, for: f.request, schedule: f.schedule)
        }
    }

    func testFailedAndUncertainReportsProtectPrivateDiagnostics() async throws {
        let f = try JitReportingFixture()
        let port = JitReportingNotificationProbe()
        let workflow = try f.workflow(port, current: f.current())
        let known = try await workflow.present(
            f.observation(.failed(f.error(.transportFailure, certainty: .unavailable))),
            for: f.request, schedule: f.schedule)
        let uncertain = try await workflow.present(
            f.observation(.failed(f.error(.unknownOutcome, certainty: .unknown))),
            for: f.request, schedule: f.schedule)
        XCTAssertEqual(known.state, .failed(.transportFailure))
        XCTAssertEqual(uncertain.state, .recoveryRequired)
        XCTAssertEqual(uncertain.operation, f.request.context.operation)
        for diagnostic in [String(describing: known), String(reflecting: uncertain), String(reflecting: try f.current())] {
            XCTAssertFalse(diagnostic.contains("private-jit-report"))
            XCTAssertFalse(diagnostic.contains(f.session.rawValue.uuidString))
            XCTAssertFalse(diagnostic.contains(f.request.deviceID.rawValue.uuidString))
        }
        let events = await port.events
        XCTAssertTrue(events.isEmpty)
    }

    func testUnknownSchedulePreservesExactOriginalEventWithoutToastOrRedispatch() async throws {
        let f = try JitReportingFixture()
        let port = JitReportingNotificationProbe(uncertain: true)
        let workflow = try f.workflow(port, current: f.current(succeeded: true))
        let proof = try f.observation(.independentlyVerified(.init(level: .independentlyObserved)))
        let report = try await workflow.present(proof, for: f.request, schedule: f.schedule)
        guard case .notificationOutcomeUnknown(let event, let receipt) = report.presentation else {
            return XCTFail("Expected uncertain presentation")
        }
        XCTAssertEqual(event.idempotencyKey, f.request.requestID)
        XCTAssertEqual(receipt?.hasUnknownScheduleOutcome, true)
        let events = await port.events
        XCTAssertEqual(events, [event])
    }

    func testCancellationAfterAuthorityReadDoesNotDeliverPresentation() async throws {
        let f = try JitReportingFixture()
        let probe = JitReportingNotificationProbe()
        let current = try f.current(succeeded: true)
        let workflow = JitSuccessErrorReporting(notifications: probe, clock: JitReportingClock(), wallClock: { f.wall },
            readCurrent: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return current
            })
        let proof = try f.observation(.independentlyVerified(.init(level: .independentlyObserved)))
        let task = Task { try await workflow.present(proof, for: f.request, schedule: f.schedule) }
        await expect(.cancelled) { _ = try await task.value }
        let queries = await probe.queries
        XCTAssertTrue(queries.isEmpty)
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-jit-report"), file: file, line: line)
        }
    }
}

private struct JitReportingFixture: Sendable {
    let request: JITRequest
    let context: NotificationContext
    let session = JITSessionID(UUID())
    let digest: SHA256Digest
    let wall = Date(timeIntervalSince1970: 100)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 80))

    init(direct: Bool = false) throws {
        let device = DeviceID(UUID())
        let key = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.private-jit-report"))
        let bound = InstalledApplicationRevisionBinding(installedApplicationID: .init(UUID()), key: key,
            revision: try .init(rawValue: 1))
        let scope = try Scope(installationID: .init(UUID()), deviceID: device, appID: .installed(key))
        let generations = ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let frozen = DeviceRequestContext(operation: operation, scope: scope, generations: generations, deadline: deadline)
        let process = try JITProcessIdentity(deviceID: device, application: bound,
            snapshot: .init(bundleID: key.effectiveBundleID, processID: 47, generation: .init(rawValue: 2),
                            evidence: .init(level: .independentlyObserved)),
            processStartObservationID: .init(UUID()), processGeneration: .init(rawValue: 1))
        digest = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let capabilityKey = try CapabilityKey(backend: DeviceBackendRevision(identifier: "fixture", revision: "1"),
            artifactDigest: digest, osBuild: "23B321", deviceFamily: "Fixture", protocolKind: .remotePairing,
            route: .localNetwork, service: .init("fixture"), featureVariant: "fixture")
        let capability = try CapabilityRequest(target: device, capability: direct ? .debugAttach : .processQuery,
            key: capabilityKey, context: frozen)
        let origin = try JITServerOrigin(XCTUnwrap(URL(string: "https://private-jit-report.example.test:8443")))
        request = try JITRequest(context: frozen, application: bound, process: process, protocolKind: .remotePairing,
            executionPath: direct ? .direct : .server(origin), interactionPolicy: .foreground,
            capabilityRequest: capability, requiredServices: [])
        context = try NotificationContext(scope: scope, generations: generations, notificationGeneration: .init(rawValue: 1))
    }

    var schedule: NotificationScheduleConstraints {
        get throws { try .init(fireAt: wall, expiresAt: wall.addingTimeInterval(30)) }
    }

    func current(succeeded: Bool = false, recoveryRequired: Bool = false, foreground: Bool = true,
                 sessionGeneration: UInt64 = 1,
                 attempt: AttemptID? = nil) throws -> JitSuccessErrorReporting.Current {
        let identity = request.context.operation
        let frozen = try FrozenContext(operationID: identity.operationID, scope: context.scope,
            configurationRevision: .init(rawValue: 1), generations: context.generations,
            deadline: .init(instant: wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .jit, context: frozen, requestID: XCTUnwrap(identity.requestID),
            version: .init(revision: 1, digest: digest), deadline: deadline)
        var snapshot = try OperationSnapshot(plan: plan, attemptID: attempt ?? identity.attemptID)
        let now = JitReportingClock().now()
        func step(_ state: OperationState, _ evidence: OperationTransitionEvidence) throws {
            let event = OperationEvent(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
                expectedRevision: snapshot.revision, payload: .transition(to: state, evidence: evidence))
            snapshot = try OperationReducer().reduce(snapshot, event)
        }
        try step(.queued, .planAdmitted(.init(requestID: plan.requestID, version: plan.version,
            disposition: .accepted, at: now)))
        try step(.running, .readiness(.init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
            currentGenerations: frozen.generations, at: now)))
        if succeeded {
            try step(.succeeded, .committed(.init(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
                planVersion: plan.version, observedEffectIDs: [], outcomeDigest: digest, committedAt: wall), at: now))
        } else if recoveryRequired {
            try step(.recoveryRequired, .uncertainOutcome(.commitOutcomeUnknown))
        }
        return .init(context: context, process: request.process, services: request.requiredServices, sessionID: session,
            sessionGeneration: .init(rawValue: sessionGeneration), operation: snapshot, foreground: foreground)
    }

    func observation(_ state: JITObservationState, expiresAt: UInt64 = 60,
                     observedAt: UInt64 = 2) throws -> JITObservation {
        try .init(sessionID: session, sessionGeneration: .init(rawValue: 1), request: request,
            serviceGenerations: request.requiredServices, state: state,
            observedAt: .init(uptimeNanoseconds: observedAt), expiresAt: .init(uptimeNanoseconds: expiresAt))
    }

    func error(_ code: FailureCode, certainty: EffectCertainty) -> Failure {
        Failure.normalized(NSError(domain: "private-jit-report raw HTML", code: 404),
            as: .init(domain: .transport, code: code, phase: .observing, retry: .never,
                effectCertainty: certainty, recoveryAction: .none),
            operationID: request.context.operation.operationID, attemptID: request.context.operation.attemptID,
            scope: context.scope)
    }

    func workflow(_ port: JitReportingNotificationProbe, current: JitSuccessErrorReporting.Current)
        -> JitSuccessErrorReporting {
        .init(notifications: port, clock: JitReportingClock(), wallClock: { wall }, readCurrent: { _ in current })
    }
}

private struct JitReportingClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private actor JitReportingNotificationProbe: NotificationsPort {
    private let status: NotificationAuthorizationStatus
    private let uncertain: Bool
    private(set) var queries: [AuthorizationRequest] = []
    private(set) var events: [NotificationEvent] = []

    init(status: NotificationAuthorizationStatus = .authorized, uncertain: Bool = false) {
        self.status = status
        self.uncertain = uncertain
    }

    func authorization(_ request: AuthorizationRequest) throws -> AuthorizationObservation {
        queries.append(request)
        return try .init(requestID: request.requestID, context: request.context, status: status,
            permissions: status == .denied ? [] : [.alert], observedAt: JitReportingClock().now(),
            evidence: .init(level: .independentlyObserved))
    }

    func apply(_ event: NotificationEvent) throws -> NotificationScheduleReceipt {
        events.append(event)
        let failure = Failure(classification: .init(domain: .system, code: .unknownOutcome, phase: .submitted,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
        let outcome: NotificationScheduleOutcome = uncertain
            ? .unknown(failure) : .scheduled(.init(level: .serviceAcknowledged))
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
