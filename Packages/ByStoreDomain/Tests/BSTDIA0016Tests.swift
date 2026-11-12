import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTDIA0016Tests: XCTestCase {
    func testPublicContractIsSendableRedactedNonCodableAndExternallyConformable() async throws {
        requireSendable((any DiagnosticsPort).self)
        requireSendable(SanitizedEvent.self)
        requireSendable(HealthScope.self)
        requireSendable(HealthReport.self)
        requireSendable(DiagnosticObservation.self)
        requireSendable(DiagnosticExport.self)
        requireSendable(ExplorerQuery.self)
        requireSendable(ExplorerEntry.self)
        requireSendable(MaintenanceRequest.self)
        requireSendable(MaintenanceAuthorization.self)
        requireSendable(MaintenanceReceipt.self)

        let fixture = try Fixture()
        let report = try fixture.report()
        let export = try fixture.export()
        let lease = try fixture.lease(for: export)
        let request = try fixture.maintenanceRequest()
        let receipt = try fixture.receipt(for: request)
        let query = try fixture.explorerQuery()
        let entry = try fixture.entry(for: query)
        let fake: any DiagnosticsPort = SyntheticDiagnosticsPort(
            report: report,
            lease: lease,
            receipt: receipt,
            entries: [entry]
        )

        XCTAssertFalse(isCodable(SanitizedEvent.self))
        XCTAssertFalse(isCodable(DiagnosticObservation.self))
        XCTAssertFalse(isCodable(HealthScope.self))
        XCTAssertFalse(isCodable(DiagnosticExport.self))
        XCTAssertFalse(isCodable(ExplorerEntry.self))
        XCTAssertFalse(isCodable(MaintenanceAuthorization.self))
        XCTAssertFalse(report.description.contains(fixture.deviceID.rawValue.uuidString))
        XCTAssertFalse(export.debugDescription.contains(fixture.operation.operationID.rawValue.uuidString))
        XCTAssertFalse(lease.description.contains(lease.id.uuidString))
        XCTAssertFalse(receipt.debugDescription.contains(fixture.operation.attemptID.rawValue.uuidString))
        XCTAssertFalse(entry.description.contains(entry.reference.id.uuidString))

        try await fake.record(try fixture.event())
        let returnedReport = try await fake.health(fixture.healthScope())
        let returnedLease = try await fake.export(export)
        let returnedReceipt = try await fake.maintain(request, authorization: fixture.authorization(for: request))
        let returnedEntries = try await fake.inspectFiles(query, capability: fixture.fileScope())
        XCTAssertEqual(returnedReport.revision, fixture.revision)
        XCTAssertEqual(returnedLease, lease)
        XCTAssertEqual(returnedReceipt, receipt)
        XCTAssertEqual(returnedEntries, [entry])
    }

    func testSanitizedEventsUseClosedAllowlistAndRejectInvalidCodesOrDates() throws {
        let fixture = try Fixture()
        let event = try fixture.event()
        XCTAssertEqual(event.category, .operation)
        XCTAssertEqual(event.code.rawValue, 7)
        XCTAssertFalse(event.description.contains(fixture.operation.operationID.rawValue.uuidString))
        XCTAssertFalse(event.debugDescription.contains("password"))
        XCTAssertFalse(isCodable(SanitizedEvent.self))

        XCTAssertThrowsError(try SanitizedEventCode(rawValue: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try SanitizedEvent(
            category: .operation,
            code: SanitizedEventCode(rawValue: 1),
            correlation: fixture.operation,
            occurredAt: Date(timeIntervalSince1970: .infinity)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testHealthRequiresIndependentFreshEvidenceAndBindsScopeRevisionAndGeneration() throws {
        let fixture = try Fixture()
        let scope = try fixture.healthScope(expectedRevision: fixture.revision)
        let report = try fixture.report(scope: scope)

        XCTAssertNoThrow(try report.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(200),
            monotonicNow: fixture.now
        ))
        XCTAssertFalse(String(describing: report.observations[0].outcome)
            .contains(fixture.operation.operationID.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: report.observations[0].outcome)
            .contains(fixture.deviceID.rawValue.uuidString))
        XCTAssertThrowsError(try report.validate(
            currentScope: fixture.otherScope(),
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(200),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try report.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.otherGenerations,
            wallClockNow: Fixture.date(200),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try fixture.report(scope: scope, revision: DiagnosticRevision(rawValue: 10))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try DiagnosticObservation(
            probe: .backend,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(evidence: .serviceAcknowledged),
                validUntil: Fixture.date(600)
            )
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let staleFailure = fixture.failure(.staleGeneration, certainty: .unavailable)
        let stale = try DiagnosticObservation(probe: .device, outcome: .stale(nil, staleFailure))
        let wrongScopeObservation = try DiagnosticObservation(
            probe: .device,
            outcome: .stale(
                fixture.observation(scope: fixture.otherScope()),
                staleFailure
            )
        )
        let unavailable = try DiagnosticObservation(
            probe: .device,
            outcome: .unavailable(fixture.failure(.unavailable, certainty: .unavailable))
        )
        let partial = try DiagnosticObservation(
            probe: .device,
            outcome: .partial(fixture.failure(
                .partialEffect,
                certainty: .partial,
                retry: .afterReconciliation,
                recovery: .reconcileEffect
            ))
        )
        let unknown = try DiagnosticObservation(
            probe: .device,
            outcome: .unknown(fixture.failure(
                .unknownOutcome,
                certainty: .unknown,
                retry: .afterReconciliation,
                recovery: .reconcileEffect
            ))
        )
        XCTAssertNoThrow(try HealthReport(request: fixture.healthScope(), revision: fixture.revision, observations: [stale]))
        XCTAssertThrowsError(try HealthReport(
            request: fixture.healthScope(),
            revision: fixture.revision,
            observations: [wrongScopeObservation]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertNoThrow(try HealthReport(request: fixture.healthScope(), revision: fixture.revision, observations: [unavailable]))
        XCTAssertNoThrow(try HealthReport(request: fixture.healthScope(), revision: fixture.revision, observations: [partial]))
        XCTAssertNoThrow(try HealthReport(request: fixture.healthScope(), revision: fixture.revision, observations: [unknown]))
    }

    func testHealthReportSeparatesConstructionIdentityFromCallerSuppliedFreshness() throws {
        let fixture = try Fixture()
        let request = try fixture.healthScope(expectedRevision: fixture.revision)
        let expiring = try DiagnosticObservation(
            probe: .device,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(observedAt: Fixture.date(100)),
                validUntil: Fixture.date(150)
            )
        )

        // The operation deadline is at wall time 500. The health evidence remains usable
        // until its own validity bound, so report construction must not evaluate it at 500.
        let report = try HealthReport(request: request, revision: fixture.revision, observations: [expiring])
        XCTAssertNoThrow(try report.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(149),
            monotonicNow: fixture.now
        ))
        XCTAssertThrowsError(try report.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(150),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let futureDated = try DiagnosticObservation(
            probe: .device,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(observedAt: Fixture.date(121)),
                validUntil: Fixture.date(200)
            )
        )
        let futureReport = try HealthReport(request: request, revision: fixture.revision, observations: [futureDated])
        XCTAssertThrowsError(try futureReport.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(120),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let staleFailure = fixture.failure(.staleGeneration, certainty: .unavailable)
        let futureStaleObservation = try DiagnosticObservation(
            probe: .device,
            outcome: .stale(
                fixture.observation(observedAt: Fixture.date(121)),
                staleFailure
            )
        )
        let futureStaleReport = try HealthReport(
            request: request,
            revision: fixture.revision,
            observations: [futureStaleObservation]
        )
        XCTAssertThrowsError(try futureStaleReport.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(120),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        XCTAssertThrowsError(try DiagnosticObservation(
            probe: .device,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(observedAt: Fixture.date(100)),
                validUntil: Fixture.date(100)
            )
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let wrongOperation = try DiagnosticObservation(
            probe: .device,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(operationID: Fixture.operationID(91)),
                validUntil: Fixture.date(200)
            )
        )
        let wrongScope = try DiagnosticObservation(
            probe: .device,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(scope: try fixture.otherScope()),
                validUntil: Fixture.date(200)
            )
        )
        let wrongGeneration = try DiagnosticObservation(
            probe: .device,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(generations: fixture.otherGenerations),
                validUntil: Fixture.date(200)
            )
        )
        for mismatched in [wrongOperation, wrongScope, wrongGeneration] {
            XCTAssertThrowsError(try HealthReport(
                request: request,
                revision: fixture.revision,
                observations: [mismatched]
            )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        }

        XCTAssertThrowsError(try DiagnosticObservation(
            probe: .device,
            outcome: .confirmed(
                .satisfied,
                observation: fixture.observation(evidence: .serviceAcknowledged),
                validUntil: Fixture.date(200)
            )
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let unavailable = try DiagnosticObservation(
            probe: .device,
            outcome: .unavailable(fixture.failure(.unavailable, certainty: .unavailable))
        )
        let partial = try DiagnosticObservation(
            probe: .backend,
            outcome: .partial(fixture.failure(
                .partialEffect,
                certainty: .partial,
                retry: .afterReconciliation,
                recovery: .reconcileEffect
            ))
        )
        let unknown = try DiagnosticObservation(
            probe: .route,
            outcome: .unknown(fixture.failure(
                .unknownOutcome,
                certainty: .unknown,
                retry: .afterReconciliation,
                recovery: .reconcileEffect
            ))
        )
        let nonConfirmedRequest = try fixture.healthScope(probes: [.device, .backend, .route])
        let nonConfirmedReport = try HealthReport(
            request: nonConfirmedRequest,
            revision: fixture.revision,
            observations: [unavailable, partial, unknown]
        )
        XCTAssertNoThrow(try nonConfirmedReport.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(125),
            monotonicNow: fixture.now
        ))
        for observation in nonConfirmedReport.observations {
            if case .confirmed = observation.outcome {
                XCTFail("Non-confirmed health outcomes must remain non-confirmed")
            }
        }
    }

    func testHealthRequestsRejectDuplicatesMissingScopeAndExpiredOrCancelledContexts() async throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.healthScope(probes: [.device, .device])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.healthScope(probes: [.device]).validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.otherGenerations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try fixture.healthScope().validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: MonotonicInstant(uptimeNanoseconds: 100)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }

        let failureCode = await awaitCancelledValidation(fixture: fixture)
        XCTAssertEqual(failureCode, .cancelled)
    }

    func testDiagnosticExportRequiresSanitizedConsentBoundsAndExactLease() throws {
        let fixture = try Fixture()
        let request = try fixture.export()
        XCTAssertNoThrow(try request.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        ))
        let lease = try fixture.lease(for: request)
        XCTAssertNoThrow(try request.validate(
            lease: lease,
            handoffID: fixture.handoffID,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        ))
        XCTAssertThrowsError(try request.validate(
            lease: lease,
            handoffID: Fixture.uuid(90),
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try request.validate(
            currentScope: fixture.otherScope(),
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try request.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: MonotonicInstant(uptimeNanoseconds: 100)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
        XCTAssertThrowsError(try fixture.export(maximumEntries: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.export(maximumBytes: DiagnosticExport.maximumByteCount + 1)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.export(protection: fixture.protection(consent: false))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.export(protection: fixture.protection(owner: .backup))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let expired = try fixture.lease(for: request)
        XCTAssertThrowsError(try request.validate(
            lease: expired,
            handoffID: fixture.handoffID,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: MonotonicInstant(uptimeNanoseconds: 80)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
    }

    func testExplorerUsesProtectedFileCapabilityAndPathlessBoundedEntries() throws {
        let fixture = try Fixture()
        let query = try fixture.explorerQuery()
        let capability = try fixture.fileScope()
        let entry = try fixture.entry(for: query)

        XCTAssertNoThrow(try query.validate(
            capability: capability,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        ))
        XCTAssertNoThrow(try query.validate([entry]))
        XCTAssertThrowsError(try query.validate(
            capability: fixture.fileScope(owner: .backup),
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try query.validate(
            capability: fixture.fileScope(rootID: Fixture.uuid(99)),
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try query.validate(
            capability: fixture.fileScope(),
            currentScope: fixture.scope,
            currentGenerations: fixture.otherGenerations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try query.validate(
            capability: fixture.fileScope(),
            currentScope: fixture.otherScope(),
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try query.validate(
            capability: fixture.fileScope(deadline: fixture.expiredDeadline),
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            wallClockNow: Fixture.date(100),
            monotonicNow: MonotonicInstant(uptimeNanoseconds: 100)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
        XCTAssertThrowsError(try SanitizedFileName("../secret.key")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try SanitizedFileName(String(repeating: "a", count: 256))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let invalidReference = try ProtectedFileReference(
            id: Fixture.uuid(51),
            rootID: query.rootID,
            owner: .backup,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: SHA256Digest(bytes: Data(repeating: 0xA5, count: 32)),
            byteCount: 16,
            revision: 1
        )
        XCTAssertThrowsError(try ExplorerEntry(
            reference: invalidReference,
            parentID: query.parentID,
            name: SanitizedFileName("backup.zip"),
            kind: .file,
            for: query
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertFalse(entry.debugDescription.contains("/"))
        XCTAssertFalse(entry.debugDescription.contains(entry.name.value))
    }

    func testMaintenanceRequiresAttemptBoundOwnerAuthorizationAndCurrentScope() async throws {
        let fixture = try Fixture()
        let request = try fixture.maintenanceRequest()
        let authorization = try fixture.authorization(for: request)
        XCTAssertNoThrow(try authorization.validate(
            request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            consumedDecisionIDs: [],
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        ))
        XCTAssertThrowsError(try authorization.validate(
            request,
            currentScope: fixture.otherScope(),
            currentGenerations: fixture.generations,
            consumedDecisionIDs: [],
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try authorization.validate(
            request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            consumedDecisionIDs: [authorization.decisionRequest.id],
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        ))
        XCTAssertThrowsError(try fixture.authorization(for: request, authorizeWrongAction: true).validate(
            request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            consumedDecisionIDs: [],
            wallClockNow: Fixture.date(100),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try authorization.validate(
            request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            consumedDecisionIDs: [],
            wallClockNow: Fixture.date(500),
            monotonicNow: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }

        let cancellationCode = await Task.detached { () -> FailureCode? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try request.validate(
                    currentScope: fixture.scope,
                    currentGenerations: fixture.generations,
                    wallClockNow: Fixture.date(100)
                )
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil
            }
        }.value
        XCTAssertEqual(cancellationCode, .cancelled)

        XCTAssertThrowsError(try fixture.maintenanceRequest(actions: [
            .clearDiagnosticHistory(id: MaintenanceActionID(rawValue: Fixture.uuid(63)), throughRevision: fixture.revision),
            .clearDiagnosticHistory(id: MaintenanceActionID(rawValue: Fixture.uuid(63)), throughRevision: fixture.revision)
        ])) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let expiredAnswer = try fixture.authorization(for: request)
        XCTAssertThrowsError(try expiredAnswer.validate(
            request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            consumedDecisionIDs: [],
            wallClockNow: Fixture.date(100),
            monotonicNow: MonotonicInstant(uptimeNanoseconds: 100)
        ))
    }

    func testMaintenanceReceiptPreservesLastGoodAndNeverPromotesUnverifiedOrUnknownEffects() throws {
        let fixture = try Fixture()
        let request = try fixture.maintenanceRequest(expectedRevision: DiagnosticRevision(rawValue: 2))
        let rename = MaintenanceAction.renameFile(
            id: MaintenanceActionID(rawValue: Fixture.uuid(86)),
            fileID: Fixture.uuid(87),
            expectedRevision: 2,
            rootID: fixture.rootID,
            owner: .diagnostics,
            destinationName: try SanitizedFileName("private-key.pem")
        )
        XCTAssertFalse(String(describing: rename).contains("private-key.pem"))
        XCTAssertFalse(String(reflecting: rename.id).contains(rename.id.rawValue.uuidString))
        let committed = try MaintenanceActionResult(
            actionID: request.actions[0].id,
            outcome: .committed(fixture.effectReceipt(), revision: DiagnosticRevision(rawValue: 3))
        )
        let receipt = try MaintenanceReceipt(
            request: request,
            lastGoodRevision: DiagnosticRevision(rawValue: 3),
            results: [committed]
        )
        XCTAssertEqual(receipt.lastGoodRevision.rawValue, 3)
        XCTAssertThrowsError(try MaintenanceReceipt(
            request: request,
            lastGoodRevision: DiagnosticRevision(rawValue: 2),
            results: [committed]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try MaintenanceActionResult(
            actionID: request.actions[0].id,
            outcome: .committed(fixture.effectReceipt(evidence: .serviceAcknowledged), revision: DiagnosticRevision(rawValue: 3))
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let failed = try MaintenanceActionResult(
            actionID: request.actions[0].id,
            outcome: .failed(fixture.failure(.persistenceFailure, certainty: .unavailable))
        )
        let failedReceipt = try MaintenanceReceipt(
            request: request,
            lastGoodRevision: request.expectedRevision,
            results: [failed]
        )
        XCTAssertEqual(failedReceipt.lastGoodRevision, request.expectedRevision)

        let partialFailure = fixture.failure(
            .partialEffect,
            certainty: .partial,
            retry: .afterReconciliation,
            recovery: .reconcileEffect
        )
        let partial = try MaintenanceActionResult(
            actionID: request.actions[0].id,
            outcome: .partial(partialFailure, recoveryEffectID: EffectID(rawValue: Fixture.uuid(84)))
        )
        let unknownFailure = fixture.failure(
            .unknownOutcome,
            certainty: .unknown,
            retry: .afterReconciliation,
            recovery: .reconcileEffect
        )
        let unknown = try MaintenanceActionResult(
            actionID: request.actions[0].id,
            outcome: .unknown(unknownFailure, recoveryEffectID: EffectID(rawValue: Fixture.uuid(85)))
        )
        XCTAssertFalse(String(describing: unknown.outcome)
            .contains(Fixture.uuid(85).uuidString))
        XCTAssertNoThrow(try MaintenanceReceipt(request: request, lastGoodRevision: request.expectedRevision, results: [partial]))
        XCTAssertNoThrow(try MaintenanceReceipt(request: request, lastGoodRevision: request.expectedRevision, results: [unknown]))

        let mismatchedFailure = fixture.failure(
            .unknownOutcome,
            certainty: .unknown,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operation: OperationIdentity(operationID: Fixture.operationID(92), attemptID: fixture.operation.attemptID),
            scope: fixture.scope
        )
        let mismatchedUnknown = try MaintenanceActionResult(
            actionID: request.actions[0].id,
            outcome: .unknown(mismatchedFailure, recoveryEffectID: EffectID(rawValue: Fixture.uuid(93)))
        )
        XCTAssertThrowsError(try MaintenanceReceipt(
            request: request,
            lastGoodRevision: request.expectedRevision,
            results: [mismatchedUnknown]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
    }

    func testMaintenanceReceiptUsesMaximumReportedRevisionWithoutInventingOrderingRules() throws {
        let fixture = try Fixture()
        let actions: [MaintenanceAction] = [
            .renameFile(
                id: MaintenanceActionID(rawValue: Fixture.uuid(91)),
                fileID: Fixture.uuid(97),
                expectedRevision: 2,
                rootID: fixture.rootID,
                owner: .diagnostics,
                destinationName: try SanitizedFileName("first.log")
            ),
            .renameFile(
                id: MaintenanceActionID(rawValue: Fixture.uuid(92)),
                fileID: Fixture.uuid(98),
                expectedRevision: 2,
                rootID: fixture.rootID,
                owner: .diagnostics,
                destinationName: try SanitizedFileName("second.log")
            ),
            .renameFile(
                id: MaintenanceActionID(rawValue: Fixture.uuid(93)),
                fileID: Fixture.uuid(99),
                expectedRevision: 2,
                rootID: fixture.rootID,
                owner: .diagnostics,
                destinationName: try SanitizedFileName("third.log")
            )
        ]
        let request = try fixture.maintenanceRequest(
            expectedRevision: DiagnosticRevision(rawValue: 2),
            actions: actions
        )

        func committedReceipt(effectID: UInt8) -> EffectReceipt {
            EffectReceipt(
                operationID: fixture.operation.operationID,
                effectID: EffectID(rawValue: Fixture.uuid(effectID)),
                scope: fixture.scope,
                generations: fixture.generations,
                subjectIDs: [],
                recordedAt: Fixture.date(120),
                certainty: .confirmed,
                evidence: RedactedEvidence(level: .independentlyObserved)
            )
        }

        let committed = try [
            MaintenanceActionResult(
                actionID: actions[0].id,
                outcome: .committed(committedReceipt(effectID: 94), revision: DiagnosticRevision(rawValue: 5))
            ),
            MaintenanceActionResult(
                actionID: actions[1].id,
                outcome: .committed(committedReceipt(effectID: 95), revision: DiagnosticRevision(rawValue: 7))
            ),
            MaintenanceActionResult(
                actionID: actions[2].id,
                outcome: .committed(committedReceipt(effectID: 96), revision: DiagnosticRevision(rawValue: 7))
            )
        ]
        let receipt = try MaintenanceReceipt(
            request: request,
            lastGoodRevision: DiagnosticRevision(rawValue: 7),
            results: [committed[1], committed[0], committed[2]]
        )

        XCTAssertEqual(receipt.lastGoodRevision.rawValue, 7)
        XCTAssertEqual(receipt.results.count, actions.count)
    }

    func testInjectedPortFailureRemainsTypedAndDiagnosticDescriptionsStayRedacted() async throws {
        let fixture = try Fixture()
        let fake = SyntheticDiagnosticsPort(
            report: try fixture.report(),
            lease: try fixture.lease(for: fixture.export()),
            receipt: try fixture.receipt(for: fixture.maintenanceRequest()),
            entries: [],
            injectedFailure: fixture.failure(.persistenceFailure, certainty: .unavailable)
        )
        do {
            _ = try await fake.health(fixture.healthScope())
            XCTFail("Expected the synthetic adapter failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertFalse(String(describing: failure).contains("password"))
        }
    }
}

private struct Fixture {
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = AccountID(rawValue: Self.uuid(2))
    let teamID = AppleTeamID("TEAM000001")
    let deviceID = DeviceID(rawValue: Self.uuid(3))
    let scope: Scope
    let generations = ContextGenerations(
        account: AccountGeneration(rawValue: 4),
        session: SessionGeneration(rawValue: 5),
        team: TeamGeneration(rawValue: 6),
        device: DeviceGeneration(rawValue: 7)
    )
    let operation: OperationIdentity
    let context: FrozenContext
    let now = MonotonicInstant(uptimeNanoseconds: 20)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 90))
    let expiredDeadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20))
    let revision = DiagnosticRevision(rawValue: 2)
    let rootID = Self.uuid(20)
    let handoffID = Self.uuid(21)

    init() throws {
        scope = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID,
            deviceID: deviceID
        )
        operation = OperationIdentity(
            operationID: Self.operationID(10),
            attemptID: Self.attemptID(11),
            requestID: Self.requestID(12)
        )
        context = try FrozenContext(
            operationID: operation.operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations,
            deadline: OperationDeadline(instant: Self.date(500)),
            interactionPolicy: .foreground
        )
    }

    func event() throws -> SanitizedEvent {
        try SanitizedEvent(
            category: .operation,
            code: SanitizedEventCode(rawValue: 7),
            correlation: operation,
            occurredAt: Self.date(100)
        )
    }

    func healthScope(
        probes: [HealthProbe] = [.device],
        expectedRevision: DiagnosticRevision? = nil,
        deadline: MonotonicDeadline? = nil
    ) throws -> HealthScope {
        try HealthScope(
            operation: operation,
            context: context,
            probes: probes,
            expectedRevision: expectedRevision,
            deadline: deadline ?? self.deadline
        )
    }

    func observation(
        evidence: EvidenceLevel = .independentlyObserved,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil,
        operationID: OperationID? = nil,
        observedAt: Date = Self.date(100)
    ) -> Observation {
        Observation(
            id: ObservationID(rawValue: Self.uuid(30)),
            operationID: operationID ?? operation.operationID,
            scope: scope ?? self.scope,
            generations: generations ?? self.generations,
            subjectIDs: [],
            observedAt: observedAt,
            evidence: RedactedEvidence(level: evidence)
        )
    }

    func diagnosticObservation(
        probe: HealthProbe = .device,
        evidence: EvidenceLevel = .independentlyObserved,
        validUntil: Date = Self.date(600)
    ) throws -> DiagnosticObservation {
        try DiagnosticObservation(
            probe: probe,
            outcome: .confirmed(
                .satisfied,
                observation: observation(evidence: evidence),
                validUntil: validUntil
            )
        )
    }

    func report(
        scope: HealthScope? = nil,
        revision: DiagnosticRevision? = nil,
        observations: [DiagnosticObservation]? = nil
    ) throws -> HealthReport {
        try HealthReport(
            request: scope ?? healthScope(),
            revision: revision ?? self.revision,
            observations: observations ?? [diagnosticObservation()]
        )
    }

    func export(
        protection: ExportProtection? = nil,
        maximumEntries: Int = 100,
        maximumBytes: UInt64 = 4_096,
        deadline: MonotonicDeadline? = nil
    ) throws -> DiagnosticExport {
        try DiagnosticExport(
            operation: operation,
            context: context,
            revision: revision,
            categories: [.operation, .health],
            maximumEntries: maximumEntries,
            maximumBytes: maximumBytes,
            protection: protection ?? self.protection(),
            deadline: deadline ?? self.deadline
        )
    }

    func protection(
        owner: ProtectedValueOwner = .diagnostics,
        consent: Bool = true
    ) -> ExportProtection {
        ExportProtection(
            owner: owner,
            purpose: owner == .diagnostics ? .diagnosticsExport : .backup,
            recipientID: Self.uuid(40),
            destination: .documentPicker,
            format: owner == .diagnostics ? .diagnosticsArchive : .backupArchive,
            mode: .sanitized,
            explicitConsent: consent,
            requiresPassphrase: false,
            passphrase: nil
        )
    }

    func lease(
        for export: DiagnosticExport,
        deadline: MonotonicDeadline? = nil
    ) throws -> ExportLease {
        try ExportLease(
            id: Self.uuid(41),
            stagedOutputID: Self.uuid(42),
            rootID: rootID,
            handoffID: handoffID,
            owner: .diagnostics,
            protection: export.protection,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline ?? MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 80)),
            issuedAt: now
        )
    }

    func fileScope(
        owner: ProtectedValueOwner = .diagnostics,
        rootID: UUID? = nil,
        deadline: MonotonicDeadline? = nil,
        actions: Set<FileAction> = [.enumerate, .copy, .rename, .delete]
    ) throws -> FileScope {
        try FileScope(
            rootID: rootID ?? self.rootID,
            owner: owner,
            operation: operation,
            scope: scope,
            generations: generations,
            allowedActions: actions,
            deadline: deadline ?? self.deadline
        )
    }

    func explorerQuery(
        owner: ProtectedValueOwner = .diagnostics,
        maximumEntries: Int = 20
    ) throws -> ExplorerQuery {
        try ExplorerQuery(
            operation: operation,
            context: context,
            owner: owner,
            rootID: rootID,
            maximumEntries: maximumEntries,
            deadline: deadline
        )
    }

    func entry(for query: ExplorerQuery) throws -> ExplorerEntry {
        let reference = try ProtectedFileReference(
            id: Self.uuid(50),
            rootID: query.rootID,
            owner: query.owner,
            operation: operation,
            scope: scope,
            generations: generations,
            digest: SHA256Digest(bytes: Data(repeating: 0xA5, count: 32)),
            byteCount: 16,
            revision: 1
        )
        return try ExplorerEntry(
            reference: reference,
            parentID: query.parentID,
            name: SanitizedFileName("report.log"),
            kind: .file,
            for: query
        )
    }

    func maintenanceRequest(
        expectedRevision: DiagnosticRevision? = nil,
        actions: [MaintenanceAction]? = nil
    ) throws -> MaintenanceRequest {
        try MaintenanceRequest(
            operation: operation,
            context: context,
            expectedRevision: expectedRevision ?? revision,
            actions: actions ?? [
                .clearDiagnosticHistory(
                    id: MaintenanceActionID(rawValue: Self.uuid(60)),
                    throughRevision: revision
                )
            ]
        )
    }

    func authorization(
        for request: MaintenanceRequest,
        authorizeWrongAction: Bool = false
    ) throws -> MaintenanceAuthorization {
        let decision = try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(61)),
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            generations: generations,
            deadline: deadline,
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: decision.id,
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            generations: generations,
            choice: .approve
        )
        let actionIDs = authorizeWrongAction
            ? [MaintenanceActionID(rawValue: Self.uuid(62))]
            : request.actions.map(\.id)
        return try MaintenanceAuthorization(
            operation: operation,
            context: context,
            authority: request.authority,
            authorizedActionIDs: Set(actionIDs),
            decisionRequest: decision,
            answer: answer
        )
    }

    func effectReceipt(evidence: EvidenceLevel = .independentlyObserved) -> EffectReceipt {
        EffectReceipt(
            operationID: operation.operationID,
            effectID: EffectID(rawValue: Self.uuid(70)),
            scope: scope,
            generations: generations,
            subjectIDs: [],
            recordedAt: Self.date(120),
            certainty: .confirmed,
            evidence: RedactedEvidence(level: evidence)
        )
    }

    func receipt(for request: MaintenanceRequest) throws -> MaintenanceReceipt {
        try MaintenanceReceipt(
            request: request,
            lastGoodRevision: request.expectedRevision,
            results: try request.actions.map { action in
                try MaintenanceActionResult(
                    actionID: action.id,
                    outcome: .failed(failure(.unavailable, certainty: .unavailable))
                )
            }
        )
    }

    func failure(
        _ code: FailureCode,
        certainty: EffectCertainty,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: code,
                phase: .observing,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID ?? self.operation.operationID,
            attemptID: operation?.attemptID ?? self.operation.attemptID,
            scope: scope ?? self.scope
        )
    }

    func otherScope() throws -> Scope {
        try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID,
            deviceID: DeviceID(rawValue: Self.uuid(80))
        )
    }

    var otherGenerations: ContextGenerations {
        ContextGenerations(
            account: generations.account,
            session: generations.session,
            team: generations.team,
            device: DeviceGeneration(rawValue: 81)
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (value, value, value, value, value, value, value, value,
                    value, value, value, value, value, value, value, value))
    }

    static func operationID(_ value: UInt8) -> OperationID { OperationID(rawValue: uuid(value)) }
    static func attemptID(_ value: UInt8) -> AttemptID { AttemptID(rawValue: uuid(value)) }
    static func requestID(_ value: UInt8) -> RequestID { RequestID(rawValue: uuid(value)) }
    static func date(_ value: TimeInterval) -> Date { Date(timeIntervalSince1970: value) }
}

private struct SyntheticDiagnosticsPort: DiagnosticsPort {
    let report: HealthReport
    let lease: ExportLease
    let receipt: MaintenanceReceipt
    let entries: [ExplorerEntry]
    var injectedFailure: Failure?

    func record(_ event: SanitizedEvent) async throws {
        if let injectedFailure { throw injectedFailure }
        _ = event
    }

    func health(_ scope: HealthScope) async throws -> HealthReport {
        if let injectedFailure { throw injectedFailure }
        return report
    }

    func export(_ request: DiagnosticExport) async throws -> ExportLease {
        if let injectedFailure { throw injectedFailure }
        return lease
    }

    func maintain(_ request: MaintenanceRequest, authorization: MaintenanceAuthorization) async throws -> MaintenanceReceipt {
        if let injectedFailure { throw injectedFailure }
        _ = authorization
        return receipt
    }

    func inspectFiles(_ request: ExplorerQuery, capability: FileScope) async throws -> [ExplorerEntry] {
        if let injectedFailure { throw injectedFailure }
        _ = capability
        return entries
    }
}

private func awaitCancelledValidation(fixture: Fixture) async -> FailureCode? {
    // Task cancellation is thread-local to the operation and must be observed by the validator.
    let task = Task.detached { () -> FailureCode? in
        withUnsafeCurrentTask { $0?.cancel() }
        do {
            try fixture.healthScope().validate(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                wallClockNow: Fixture.date(100),
                monotonicNow: fixture.now
            )
            return nil
        } catch let failure as Failure {
            return failure.code
        } catch {
            return nil
        }
    }
    return await task.value
}

private func requireSendable<T: Sendable>(_: T.Type) {}

private func isCodable<T>(_: T.Type) -> Bool {
    T.self is any Codable.Type
}
