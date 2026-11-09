import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTBGD0011Tests: XCTestCase {
    func testPublicContractIsSendableRedactedAndExposesNoRuntimePayloadSerialization() throws {
        requireSendable((any BackgroundPort).self)
        requireSendable(BackgroundTrigger.self)
        requireSendable(BackgroundRefreshSelection.self)
        requireSendable(BackgroundWorkReference.self)
        requireSendable(BackgroundExecutionAuthorization.self)
        requireSendable(BudgetRequest.self)
        requireSendable(BudgetLease.self)
        requireSendable(BackgroundCommittedWork.self)
        requireSendable(TriggerCompletion.self)
        requireSendable(KeepalivePolicy.self)
        requireSendable(ServiceState.self)

        let fixture = try Fixture()
        XCTAssertFalse(isCodable(BackgroundTrigger.self))
        XCTAssertFalse(isCodable(BackgroundCompletionToken.self))
        XCTAssertFalse(isCodable(BudgetRequest.self))
        XCTAssertFalse(isCodable(BudgetLease.self))
        XCTAssertFalse(isCodable(KeepalivePolicy.self))
        XCTAssertFalse(fixture.trigger.description.contains(fixture.deviceID.rawValue.uuidString))
        XCTAssertFalse(fixture.trigger.debugDescription.contains(fixture.token.id.uuidString))
        XCTAssertFalse(fixture.workReference.description.contains(fixture.operation.operationID.rawValue.uuidString))
        let budgetRequest = try fixture.budgetRequest()
        XCTAssertFalse(budgetRequest.debugDescription.contains(budgetRequest.requestID.rawValue.uuidString))

        let fake: any BackgroundPort = SyntheticBackgroundPort(
            response: try fixture.completion(),
            grantedLease: try fixture.lease(),
            state: try fixture.serviceState(),
            operations: [fixture.operation.operationID]
        )
        _ = fake
    }

    func testTriggerRequiresCorrectEphemeralCompletionTokenAndRejectsStaleOrExpiredContext() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try BackgroundTrigger(
            id: fixture.trigger.id,
            source: .fetch,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            completionToken: nil
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try BackgroundTrigger(
            id: fixture.trigger.id,
            source: .foreground,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            completionToken: fixture.token
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        XCTAssertNoThrow(try fixture.trigger.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: fixture.now
        ))
        assertFailure(.staleGeneration) {
            try fixture.trigger.validate(
                currentScope: fixture.scope,
                currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 8)),
                at: fixture.now
            )
        }
        let otherScope = try Scope(
            installationID: fixture.installationID,
            deviceID: Fixture.deviceID(76)
        )
        assertFailure(.staleGeneration) {
            try fixture.trigger.validate(
                currentScope: otherScope,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }
        assertFailure(.deadlineExceeded) {
            try fixture.trigger.validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                at: fixture.deadline.instant
            )
        }
    }

    func testRefreshSelectionIsBoundedRevisionCheckedAndNeverHeadlessForForegroundChoices() throws {
        let fixture = try Fixture()
        let selection = try fixture.selection()
        XCTAssertEqual(selection.headlessEligibleApplications.map(\.installedApplicationID), [fixture.installedID])
        XCTAssertNoThrow(try selection.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentInstalledRevisions: [fixture.installedID: fixture.installedRevision],
            at: fixture.now
        ))

        let foregroundSelection = try BackgroundRefreshSelection(
            scope: fixture.scope,
            generations: fixture.generations,
            interactionPolicy: .foreground,
            deadline: fixture.deadline,
            candidates: [fixture.candidate(reason: .eligible)]
        )
        XCTAssertTrue(foregroundSelection.headlessEligibleApplications.isEmpty)
        XCTAssertTrue(try fixture.selection(reason: .requiresForeground).headlessEligibleApplications.isEmpty)

        assertFailure(.staleGeneration) {
            try selection.validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: try InstalledApplicationRevision(rawValue: 12)],
                at: fixture.now
            )
        }
        assertFailure(.deadlineExceeded) {
            try selection.validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: fixture.installedRevision],
                at: fixture.deadline.instant
            )
        }

        XCTAssertThrowsError(try BackgroundRefreshSelection(
            scope: fixture.scope,
            generations: fixture.generations,
            interactionPolicy: .backgroundReadOnly,
            deadline: fixture.deadline,
            candidates: [fixture.candidate(), fixture.candidate()]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try BackgroundRefreshSelection(
            scope: fixture.scope,
            generations: fixture.generations,
            interactionPolicy: .backgroundReadOnly,
            deadline: fixture.deadline,
            candidates: [fixture.candidate(deviceID: Fixture.deviceID(77))]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testBudgetRequestRequiresExplicitPermissionExactWorkAndSufficientTime() throws {
        let fixture = try Fixture()
        let request = try fixture.budgetRequest()
        XCTAssertNoThrow(try request.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
            at: fixture.now
        ))

        assertFailure(.unavailable) {
            try fixture.budgetRequest(includeAuthorization: false).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }
        assertFailure(.userRejected) {
            try fixture.budgetRequest(permission: .denied).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }

        let wrongWork = try fixture.makeWork(operationID: Fixture.operationID(80), requestID: Fixture.requestID(81))
        let tooNarrowAuthorization = try fixture.authorization(work: [wrongWork])
        assertFailure(.staleGeneration) {
            try fixture.budgetRequest(authorization: tooNarrowAuthorization).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }

        let wrongMode = try fixture.authorization(permission: .userInitiatedForeground)
        assertFailure(.userRejected) {
            try fixture.budgetRequest(authorization: wrongMode).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }

        let shortAuthorization = try fixture.authorization(deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 25)))
        assertFailure(.deadlineExceeded) {
            try fixture.budgetRequest(authorization: shortAuthorization, duration: 10).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
                at: MonotonicInstant(uptimeNanoseconds: 20)
            )
        }
        let expiredAuthorization = try fixture.authorization(
            deadline: MonotonicDeadline(instant: fixture.now)
        )
        assertFailure(.deadlineExceeded) {
            try fixture.budgetRequest(authorization: expiredAuthorization).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
                at: fixture.now
            )
        }

        assertFailure(.staleGeneration) {
            try request.validate(
                currentScope: fixture.scope,
                currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 99)),
                at: fixture.now
            )
        }
        let otherScope = try Scope(
            installationID: fixture.installationID,
            deviceID: Fixture.deviceID(77)
        )
        assertFailure(.staleGeneration) {
            try request.validate(
                currentScope: otherScope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try request.validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 2),
                at: fixture.now
            )
        }
        XCTAssertThrowsError(try InstalledApplicationRevision(rawValue: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.makeWork(kind: .install)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.makeWork(identity: OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: fixture.operation.attemptID,
            requestID: nil
        ))) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testForegroundExecutionRequiresExplicitForegroundInitiation() throws {
        let fixture = try Fixture()
        let foreground = try fixture.foregroundTrigger()
        let auth = try fixture.authorization(trigger: foreground, permission: .userInitiatedForeground)
        let request = try fixture.budgetRequest(trigger: foreground, authorization: auth)
        XCTAssertNoThrow(try request.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
            at: fixture.now
        ))

        let backgroundPermission = try fixture.authorization(trigger: foreground)
        assertFailure(.userRejected) {
            try fixture.budgetRequest(trigger: foreground, authorization: backgroundPermission).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }
    }

    func testBudgetLeaseBindsRequestAndDeadlineAndEmitsCancellationSignal() async throws {
        let fixture = try Fixture()
        let request = try fixture.budgetRequest()
        let (stream, continuation) = AsyncStream.makeStream(of: BudgetLeaseInterruption.self)
        let lease = try BudgetLease(
            id: Fixture.leaseID(40),
            request: request,
            issuedAt: fixture.now,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 60)),
            cancellationSignal: stream
        )
        try lease.validate(
            for: request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
            at: MonotonicInstant(uptimeNanoseconds: 30)
        )
        XCTAssertEqual(lease.remainingNanoseconds(at: MonotonicInstant(uptimeNanoseconds: 30)), 30)
        XCTAssertEqual(lease.remainingNanoseconds(at: lease.deadline.instant), 0)
        assertFailure(.deadlineExceeded) {
            try lease.validate(
                for: request,
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
                at: lease.deadline.instant
            )
        }

        var iterator = lease.cancellationSignal.makeAsyncIterator()
        continuation.yield(.ownerCancelled)
        let interruption = await iterator.next()
        XCTAssertEqual(interruption, .ownerCancelled)
        continuation.finish()

        let otherRequest = try fixture.budgetRequest(requestID: Fixture.requestID(88))
        assertFailure(.staleGeneration) {
            try lease.validate(
                for: otherRequest,
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
                at: fixture.now
            )
        }
    }

    func testTriggerCompletionRequiresObservedCommitAndRejectsReplayOrWrongScope() throws {
        let fixture = try Fixture()
        let committed = try fixture.committedWork()
        let completion = try fixture.completion(outcome: .newData([committed]))
        XCTAssertEqual(completion.outcome.effectCertainty, .confirmed)
        XCTAssertNoThrow(try completion.validate(
            for: fixture.trigger,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations
        ))

        XCTAssertThrowsError(try fixture.completion(
            completedAt: fixture.deadline.instant,
            outcome: .newData([committed])
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
        XCTAssertThrowsError(try fixture.completion(
            completedAt: fixture.deadline.instant,
            outcome: .noData
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }

        let shortenedTrigger = try BackgroundTrigger(
            id: fixture.trigger.id,
            source: .fetch,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: MonotonicDeadline(instant: fixture.now),
            completionToken: fixture.token
        )
        assertFailure(.deadlineExceeded) {
            try completion.validate(
                for: shortenedTrigger,
                currentScope: fixture.scope,
                currentGenerations: fixture.generations
            )
        }
        let lateReconciliation = try fixture.completion(
            completedAt: MonotonicInstant(uptimeNanoseconds: 101),
            outcome: .deferred(.interrupted, committed: [committed])
        )
        XCTAssertNoThrow(try lateReconciliation.validate(
            for: fixture.trigger,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations
        ))
        XCTAssertEqual(lateReconciliation.outcome.effectCertainty, .partial)

        XCTAssertThrowsError(try fixture.completion(outcome: .newData([]))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.completion(outcome: .newData([committed, committed]))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.committedWork(receipt: try fixture.receipt(operationID: Fixture.operationID(90)))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let staleTrigger = try fixture.makeTrigger(id: Fixture.triggerID(99))
        assertFailure(.staleGeneration) {
            try completion.validate(
                for: staleTrigger,
                currentScope: fixture.scope,
                currentGenerations: fixture.generations
            )
        }
        assertFailure(.staleGeneration) {
            try completion.validate(
                for: fixture.trigger,
                currentScope: fixture.scope,
                currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 99))
            )
        }

        let unknown = fixture.unknownFailure()
        let failed = try fixture.completion(outcome: .failed(unknown, committed: []))
        XCTAssertEqual(failed.outcome.effectCertainty, .unknown)
        XCTAssertNotEqual(failed.outcome.effectCertainty, .confirmed)
        XCTAssertEqual(failed.outcome.committedWork, [])
        let partial = try fixture.completion(outcome: .failed(unknown, committed: [committed]))
        XCTAssertEqual(partial.outcome.effectCertainty, .unknown)
        XCTAssertEqual(partial.outcome.committedWork.count, 1)
        XCTAssertEqual(try fixture.completion(outcome: .noData).outcome.committedWork, [])
    }

    func testKeepaliveServicesRequirePermissionQualificationAndLifecycleStop() throws {
        let fixture = try Fixture()
        let policy = try fixture.keepalivePolicy()
        let state = try fixture.serviceState(policy: policy)
        XCTAssertEqual(state.effectCertainty, .confirmed)
        XCTAssertEqual(state.lastGoodPolicyRevision, policy.configurationRevision)
        XCTAssertNoThrow(try state.validate(
            for: policy,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentConfigurationRevision: policy.configurationRevision,
            currentServiceGeneration: policy.serviceGeneration,
            at: fixture.now
        ))

        assertFailure(.userRejected) {
            try fixture.keepalivePolicy(permitted: []).validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 1),
                currentServiceGeneration: ServiceGeneration(rawValue: 1),
                at: fixture.now
            )
        }
        XCTAssertThrowsError(try fixture.keepalivePolicy(qualified: [])) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        XCTAssertThrowsError(try fixture.keepalivePolicy(lifecycle: .logout, desired: [.audio])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        assertFailure(.staleGeneration) {
            try policy.validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 2),
                currentServiceGeneration: policy.serviceGeneration,
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try policy.validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: policy.configurationRevision,
                currentServiceGeneration: ServiceGeneration(rawValue: 2),
                at: fixture.now
            )
        }
        assertFailure(.deadlineExceeded) {
            try policy.validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentConfigurationRevision: policy.configurationRevision,
                currentServiceGeneration: policy.serviceGeneration,
                at: policy.deadline.instant
            )
        }
    }

    func testUncertainServiceUpdateDoesNotAdvanceLastGoodRevision() throws {
        let fixture = try Fixture()
        let policy = try fixture.keepalivePolicy()
        let acknowledgedOnly = try fixture.serviceState(
            policy: policy,
            evidence: RedactedEvidence(level: .serviceAcknowledged),
            lastGood: ConfigurationRevision(rawValue: 4)
        )
        XCTAssertEqual(acknowledgedOnly.effectCertainty, .unknown)
        XCTAssertNotEqual(acknowledgedOnly.lastGoodPolicyRevision, policy.configurationRevision)

        let state = try fixture.serviceState(
            policy: policy,
            disposition: .unknown(fixture.unknownFailure()),
            lastGood: ConfigurationRevision(rawValue: 4)
        )
        XCTAssertEqual(state.effectCertainty, .unknown)
        XCTAssertEqual(state.lastGoodPolicyRevision, ConfigurationRevision(rawValue: 4))
        XCTAssertNotEqual(state.lastGoodPolicyRevision, policy.configurationRevision)
        XCTAssertEqual(try fixture.serviceState(policy: policy).observations.first?.disposition, .runningObserved)

        let disabled = try fixture.keepalivePolicy(lifecycle: .logout, desired: [])
        let serviceStillRunning = try ServiceState(
            policy: disabled,
            observations: [
                KeepaliveServiceObservation(
                    service: .audio,
                    policyRevision: disabled.configurationRevision,
                    serviceGeneration: disabled.serviceGeneration,
                    disposition: .runningObserved,
                    observedAt: fixture.now,
                    evidence: RedactedEvidence(level: .independentlyObserved)
                ),
                KeepaliveServiceObservation(
                    service: .location,
                    policyRevision: disabled.configurationRevision,
                    serviceGeneration: disabled.serviceGeneration,
                    disposition: .stoppedObserved,
                    observedAt: fixture.now,
                    evidence: RedactedEvidence(level: .independentlyObserved)
                )
            ],
            cellularRestoration: nil,
            lastGoodPolicyRevision: ConfigurationRevision(rawValue: 5)
        )
        XCTAssertEqual(serviceStillRunning.effectCertainty, .partial)
        XCTAssertEqual(serviceStillRunning.lastGoodPolicyRevision, ConfigurationRevision(rawValue: 5))
    }

    func testCellularRestorationIsScopedIdempotentAndExplicitlyPartialUntilObserved() throws {
        let fixture = try Fixture()
        let intent = try fixture.restorationIntent()
        let policy = try fixture.keepalivePolicy(desired: [], restoration: intent)
        let pending = try CellularRestorationObservation(
            intent: intent,
            disposition: .pending,
            observedAt: nil,
            evidence: RedactedEvidence(level: .claim)
        )
        let state = try fixture.serviceState(
            policy: policy,
            restoration: pending,
            lastGood: ConfigurationRevision(rawValue: 3)
        )
        XCTAssertEqual(state.effectCertainty, .partial)
        XCTAssertEqual(state.cellularRestoration?.requestID, intent.requestID)
        XCTAssertNotEqual(state.lastGoodPolicyRevision, policy.configurationRevision)

        let acknowledgementOnly = try CellularRestorationObservation(
            intent: intent,
            disposition: .restored,
            observedAt: fixture.now,
            evidence: RedactedEvidence(level: .serviceAcknowledged)
        )
        let unverifiedRestoration = try fixture.serviceState(
            policy: policy,
            restoration: acknowledgementOnly,
            lastGood: ConfigurationRevision(rawValue: 3)
        )
        XCTAssertEqual(unverifiedRestoration.effectCertainty, .unknown)

        let verifiedRestoration = try CellularRestorationObservation(
            intent: intent,
            disposition: .restored,
            observedAt: fixture.now,
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        let restoredState = try fixture.serviceState(
            policy: policy,
            restoration: verifiedRestoration,
            lastGood: policy.configurationRevision
        )
        XCTAssertEqual(restoredState.effectCertainty, .confirmed)

        XCTAssertThrowsError(try CellularRestorationObservation(
            intent: intent,
            disposition: .pending,
            observedAt: fixture.now,
            evidence: RedactedEvidence(level: .claim)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try CellularRestorationIntent(
            requestID: Fixture.requestID(99),
            operation: intent.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            originalState: .enabled,
            deadline: fixture.deadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }
}

private struct Fixture {
    let installationID = Fixture.installationID(1)
    let deviceID = Fixture.deviceID(2)
    let scope: Scope
    let generations = ContextGenerations(device: DeviceGeneration(rawValue: 3))
    let now = MonotonicInstant(uptimeNanoseconds: 20)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
    let triggerID = Fixture.triggerID(4)
    let token = BackgroundCompletionToken(id: Fixture.uuid(5))
    let trigger: BackgroundTrigger
    let operation: OperationIdentity
    let operationRequestID = Fixture.requestID(6)
    let workReference: BackgroundWorkReference
    let installedID = Fixture.installedID(7)
    let installedRevision: InstalledApplicationRevision

    init() throws {
        scope = try Scope(installationID: installationID, deviceID: deviceID)
        trigger = try BackgroundTrigger(
            id: triggerID,
            source: .fetch,
            scope: scope,
            generations: generations,
            deadline: deadline,
            completionToken: token
        )
        operation = OperationIdentity(
            operationID: Fixture.operationID(8),
            attemptID: Fixture.attemptID(9),
            requestID: operationRequestID
        )
        workReference = try BackgroundWorkReference(
            identity: operation,
            kind: .profileRefresh,
            scope: scope,
            generations: generations
        )
        installedRevision = try InstalledApplicationRevision(rawValue: 11)
    }

    func makeTrigger(id: TriggerID) throws -> BackgroundTrigger {
        try BackgroundTrigger(
            id: id,
            source: .fetch,
            scope: scope,
            generations: generations,
            deadline: deadline,
            completionToken: token
        )
    }

    func foregroundTrigger() throws -> BackgroundTrigger {
        try BackgroundTrigger(
            id: triggerID,
            source: .foreground,
            scope: scope,
            generations: generations,
            deadline: deadline,
            completionToken: nil
        )
    }

    func makeWork(
        operationID: OperationID? = nil,
        requestID: RequestID? = nil,
        identity: OperationIdentity? = nil,
        kind: OperationKind = .profileRefresh
    ) throws -> BackgroundWorkReference {
        let resolvedIdentity = identity ?? OperationIdentity(
            operationID: operationID ?? operation.operationID,
            attemptID: operation.attemptID,
            requestID: requestID ?? operationRequestID
        )
        return try BackgroundWorkReference(
            identity: resolvedIdentity,
            kind: kind,
            scope: scope,
            generations: generations
        )
    }

    func authorization(
        trigger: BackgroundTrigger? = nil,
        work: [BackgroundWorkReference]? = nil,
        permission: BackgroundWorkPermission = .userEnabledBackgroundRefresh(ConfigurationRevision(rawValue: 1)),
        deadline: MonotonicDeadline? = nil
    ) throws -> BackgroundExecutionAuthorization {
        let resolvedTrigger = trigger ?? self.trigger
        return try BackgroundExecutionAuthorization(
            triggerID: resolvedTrigger.id,
            scope: resolvedTrigger.scope,
            generations: resolvedTrigger.generations,
            deadline: deadline ?? self.deadline,
            permission: permission,
            authorizedWork: work ?? [workReference]
        )
    }

    func budgetRequest(
        requestID: RequestID? = nil,
        trigger: BackgroundTrigger? = nil,
        authorization: BackgroundExecutionAuthorization? = nil,
        permission: BackgroundWorkPermission = .userEnabledBackgroundRefresh(ConfigurationRevision(rawValue: 1)),
        duration: UInt64 = 10,
        includeAuthorization: Bool = true
    ) throws -> BudgetRequest {
        let resolvedTrigger = trigger ?? self.trigger
        let resolvedAuthorization: BackgroundExecutionAuthorization?
        if includeAuthorization {
            resolvedAuthorization = try authorization ?? self.authorization(trigger: resolvedTrigger, permission: permission)
        } else {
            resolvedAuthorization = nil
        }
        return try BudgetRequest(
            requestID: requestID ?? Fixture.requestID(20),
            trigger: resolvedTrigger,
            work: [workReference],
            minimumDurationNanoseconds: duration,
            authorization: resolvedAuthorization
        )
    }

    func lease() throws -> BudgetLease {
        let request = try budgetRequest()
        let stream = AsyncStream<BudgetLeaseInterruption> { continuation in
            continuation.finish()
        }
        return try BudgetLease(
            id: Fixture.leaseID(10),
            request: request,
            issuedAt: now,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 60)),
            cancellationSignal: stream
        )
    }

    func candidate(reason: BackgroundEligibilityReason = .eligible, deviceID: DeviceID? = nil) throws -> BackgroundRefreshCandidate {
        let appDeviceID = deviceID ?? self.deviceID
        let appKey = InstalledApplicationKey(
            deviceID: appDeviceID,
            effectiveBundleID: EffectiveBundleID("org.example.synthetic")
        )
        return BackgroundRefreshCandidate(
            application: InstalledApplicationRevisionBinding(
                installedApplicationID: installedID,
                key: appKey,
                revision: installedRevision
            ),
            reason: reason,
            lastRefreshAgeNanoseconds: 5_000_000,
            expiresAt: Date(timeIntervalSince1970: 2_000)
        )
    }

    func selection(reason: BackgroundEligibilityReason = .eligible) throws -> BackgroundRefreshSelection {
        try BackgroundRefreshSelection(
            scope: scope,
            generations: generations,
            interactionPolicy: .backgroundReadOnly,
            deadline: deadline,
            candidates: [candidate(reason: reason)]
        )
    }

    func receipt(operationID: OperationID? = nil) throws -> OperationCommitReceipt {
        let digest = try SHA256Digest(hex: String(repeating: "a", count: 64))
        return OperationCommitReceipt(
            operationID: operationID ?? operation.operationID,
            attemptID: operation.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: digest),
            observedEffectIDs: [EffectID(Fixture.uuid(13))],
            outcomeDigest: digest,
            committedAt: Date(timeIntervalSince1970: 100)
        )
    }

    func committedWork(receipt: OperationCommitReceipt? = nil) throws -> BackgroundCommittedWork {
        try BackgroundCommittedWork(
            triggerID: triggerID,
            identity: operation,
            kind: .profileRefresh,
            scope: scope,
            generations: generations,
            receipt: receipt ?? self.receipt()
        )
    }

    func completion(
        completedAt: MonotonicInstant? = nil,
        outcome: TriggerCompletionOutcome = .noData
    ) throws -> TriggerCompletion {
        try TriggerCompletion(trigger: trigger, completedAt: completedAt ?? now, outcome: outcome)
    }

    func unknownFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .device,
            code: .unknownOutcome,
            phase: .observing,
            retry: .afterReconciliation,
            effectCertainty: .unknown,
            recoveryAction: .reconcileEffect
        ), operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }

    func keepalivePolicy(
        lifecycle: KeepaliveLifecycle = .active,
        desired: Set<KeepaliveService> = [.audio],
        permitted: Set<KeepaliveService> = [.audio],
        qualified: Set<KeepaliveService> = [.audio],
        restoration: CellularRestorationIntent? = nil
    ) throws -> KeepalivePolicy {
        try KeepalivePolicy(
            scope: scope,
            generations: generations,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            serviceGeneration: ServiceGeneration(rawValue: 1),
            deadline: deadline,
            lifecycle: lifecycle,
            desiredServices: desired,
            permittedServices: permitted,
            qualifiedServices: qualified,
            cellularRestoration: restoration
        )
    }

    func serviceState(
        policy: KeepalivePolicy? = nil,
        disposition: KeepaliveServiceDisposition = .runningObserved,
        observations: [KeepaliveServiceObservation]? = nil,
        restoration: CellularRestorationObservation? = nil,
        evidence: RedactedEvidence = RedactedEvidence(level: .independentlyObserved),
        lastGood: ConfigurationRevision = ConfigurationRevision(rawValue: 1)
    ) throws -> ServiceState {
        let resolvedPolicy = try policy ?? keepalivePolicy()
        let resolvedObservations = observations ?? KeepaliveService.allCases.map { service in
            let resolvedDisposition: KeepaliveServiceDisposition
            if disposition == .runningObserved {
                resolvedDisposition = resolvedPolicy.lifecycle == .active && resolvedPolicy.desiredServices.contains(service)
                    ? .runningObserved
                    : .stoppedObserved
            } else {
                resolvedDisposition = disposition
            }
            return KeepaliveServiceObservation(
                service: service,
                policyRevision: resolvedPolicy.configurationRevision,
                serviceGeneration: resolvedPolicy.serviceGeneration,
                disposition: resolvedDisposition,
                observedAt: now,
                evidence: evidence
            )
        }
        return try ServiceState(
            policy: resolvedPolicy,
            observations: resolvedObservations,
            cellularRestoration: restoration,
            lastGoodPolicyRevision: lastGood
        )
    }

    func restorationIntent(requestID: RequestID? = nil) throws -> CellularRestorationIntent {
        let id = requestID ?? Fixture.requestID(14)
        return try CellularRestorationIntent(
            requestID: id,
            operation: OperationIdentity(
                operationID: Fixture.operationID(15),
                attemptID: Fixture.attemptID(16),
                requestID: id
            ),
            scope: scope,
            generations: generations,
            originalState: .enabled,
            deadline: deadline
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value, 0, 0, 0, 0))
    }

    static func installationID(_ value: UInt8) -> InstallationID { InstallationID(uuid(value)) }
    static func deviceID(_ value: UInt8) -> DeviceID { DeviceID(uuid(value)) }
    static func triggerID(_ value: UInt8) -> TriggerID { TriggerID(uuid(value)) }
    static func operationID(_ value: UInt8) -> OperationID { OperationID(uuid(value)) }
    static func attemptID(_ value: UInt8) -> AttemptID { AttemptID(uuid(value)) }
    static func requestID(_ value: UInt8) -> RequestID { RequestID(uuid(value)) }
    static func installedID(_ value: UInt8) -> InstalledAppID { InstalledAppID(uuid(value)) }
    static func leaseID(_ value: UInt8) -> BudgetLeaseID { BudgetLeaseID(uuid(value)) }
}

private struct SyntheticBackgroundPort: BackgroundPort {
    let response: TriggerCompletion
    let grantedLease: BudgetLease
    let state: ServiceState
    let operations: [OperationID]

    func handle(_ trigger: BackgroundTrigger) async -> TriggerCompletion { response }
    func acquireBudget(_ request: BudgetRequest) async throws -> BudgetLease { grantedLease }
    func updateServices(_ policy: KeepalivePolicy) async throws -> ServiceState { state }
    func expire(_ lease: BudgetLeaseID) async {}
    func foreground() async throws -> [OperationID] { operations }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}

private func isCodable<T>(_ type: T.Type) -> Bool {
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
