import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTOPS0025Tests: XCTestCase {
    func testPublicContractsAreSendableAndOwnerPlansRemainNonCodable() throws {
        requireSendable((any AppManagementPort).self)
        requireSendable(AppCommand.self)
        requireSendable(SelectionContext.self)
        requireSendable(InstalledApplicationRecord.self)
        requireSendable(InstalledApplicationExpectation.self)
        requireSendable(AppPlan.self)
        requireSendable(AppInstalledStateSnapshot.self)
        requireSendable(AppOperationResult.self)
        requireSendable(OperationSnapshot.self)
        requireSendable(OperationEvent.self)
        requireSendable(ArtifactRef.self)
        requireSendable(AcquisitionSpec.self)
        requireSendable(BundleManifest.self)
        requireSendable(ProvisionPlan.self)
        requireSendable(ProfileSet.self)
        requireSendable(ProfileValidation.self)
        requireSendable(CapabilitySnapshot.self)

        XCTAssertFalse(isCodable(SelectionContext.self))
        XCTAssertFalse(isCodable(AppPlan.self))
        XCTAssertFalse(isCodable(AppDecisionApproval.self))
        XCTAssertFalse(isCodable(InstalledApplicationRecord.self))
    }

    func testSelectionContextBindsScopeOwnerGenerationAndInstalledRevision() throws {
        let fixture = try Fixture()
        XCTAssertNoThrow(try fixture.selection.validate(
            currentScope: fixture.scope,
            currentSelections: fixture.selection.selectedApplications,
            currentConfigurationRevision: fixture.configurationRevision,
            currentGenerations: fixture.generations,
            currentInstalledRevisions: [fixture.installedID: fixture.revision],
            at: fixture.now
        ))

        let staleGeneration = ContextGenerations(device: DeviceGeneration(rawValue: 9))
        assertFailure(.staleGeneration) {
            try fixture.selection.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: staleGeneration,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try fixture.selection.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 2),
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try fixture.selection.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: try InstalledApplicationRevision(rawValue: 3)],
                at: fixture.now
            )
        }

        let otherDevice = Fixture.deviceID(90)
        let otherScope = try Scope(
            installationID: fixture.installationID,
            deviceID: otherDevice,
            appID: .installed(InstalledApplicationKey(
                deviceID: otherDevice,
                effectiveBundleID: fixture.effectiveBundleID
            ))
        )
        assertFailure(.staleGeneration) {
            try fixture.selection.validate(
                currentScope: otherScope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.now
            )
        }
    }

    func testSelectionContextRejectsMalformedSelectionAndInclusiveExpiry() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try SelectionContext(
            scope: fixture.scope,
            selectedApplications: [],
            configurationRevision: fixture.configurationRevision,
            generations: fixture.generations,
            interactionPolicy: .foreground,
            deadline: fixture.deadline
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try InstalledApplicationRevision(rawValue: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        assertFailure(.deadlineExceeded) {
            try fixture.selection.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.deadline.instant
            )
        }

        let oversizedBatch = (0..<(SelectionContext.maximumSelections + 1)).map { index in
            ApplicationSelection.catalog(
                key: SourceApplicationKey(
                    sourceID: SourceID(Fixture.uuid(UInt8(index + 1))),
                    originalBundleID: OriginalBundleID("org.example.app\(index)")
                ),
                releaseID: nil
            )
        }
        XCTAssertThrowsError(try SelectionContext(
            scope: Scope(installationID: fixture.installationID, deviceID: fixture.deviceID),
            selectedApplications: oversizedBatch,
            configurationRevision: fixture.configurationRevision,
            generations: fixture.generations,
            interactionPolicy: .foreground,
            deadline: fixture.deadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testAppCommandMapsTheAcceptedOperationSet() {
        XCTAssertEqual(AppCommand.install.operationKind, .install)
        XCTAssertEqual(AppCommand.reinstall.operationKind, .reinstall)
        XCTAssertEqual(AppCommand.update.operationKind, .update)
        XCTAssertEqual(AppCommand.selfUpdate.operationKind, .selfUpdate)
        XCTAssertEqual(AppCommand.profileRefresh(trigger: TriggerID(Fixture.uuid(31))).operationKind, .profileRefresh)
        XCTAssertEqual(AppCommand.fullResign.operationKind, .fullResign)
        XCTAssertEqual(AppCommand.remove.operationKind, .remove)
        XCTAssertEqual(AppCommand.installHelper.operationKind, .install)
        XCTAssertEqual(AppCommand.reinstallOriginal.operationKind, .reinstall)
    }

    func testProfileRefreshRequiresAProvisioningPlan() throws {
        let fixture = try Fixture()
        let profileOperationPlan = try fixture.makeOperationPlan(kind: .profileRefresh)
        let profileCapabilities = try [
            fixture.capability(.profileList),
            fixture.capability(.profileInstall)
        ]
        assertFailure(.invalidInput) {
            _ = try AppPlan(
                command: .profileRefresh(trigger: TriggerID(Fixture.uuid(79))),
                selection: fixture.selection,
                operationPlan: profileOperationPlan,
                attemptID: fixture.attemptID,
                expectedInstalledApplications: [fixture.expectation],
                capabilitySnapshots: profileCapabilities,
                issuedAt: fixture.now
            )
        }
    }

    func testSelectionRejectsWrongTeamAndWrongApplicationWithoutRedirect() throws {
        let fixture = try Fixture()
        let source = ApplicationSelection.installed(
            id: fixture.installedID,
            key: fixture.installedKey,
            revision: fixture.revision
        )
        let otherKey = InstalledApplicationKey(
            deviceID: fixture.deviceID,
            effectiveBundleID: EffectiveBundleID("org.example.other")
        )
        let otherApplication = ApplicationSelection.installed(
            id: Fixture.installedID(77),
            key: otherKey,
            revision: fixture.revision
        )
        assertFailure(.staleGeneration) {
            try fixture.selection.validate(
                currentScope: fixture.scope,
                currentSelections: [otherApplication],
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.now
            )
        }

        let account = AccountID(Fixture.uuid(78))
        let firstTeam = AppleTeamID("TEAM-001")
        let secondTeam = AppleTeamID("TEAM-002")
        let firstScope = try Scope(
            installationID: fixture.installationID,
            accountID: account,
            teamID: firstTeam,
            deviceID: fixture.deviceID,
            appID: .installed(fixture.installedKey)
        )
        let secondScope = try Scope(
            installationID: fixture.installationID,
            accountID: account,
            teamID: secondTeam,
            deviceID: fixture.deviceID,
            appID: .installed(fixture.installedKey)
        )
        let firstGenerations = ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            session: SessionGeneration(rawValue: 1),
            team: TeamGeneration(rawValue: 1),
            device: DeviceGeneration(rawValue: 2)
        )
        let secondGenerations = ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            session: SessionGeneration(rawValue: 1),
            team: TeamGeneration(rawValue: 2),
            device: DeviceGeneration(rawValue: 2)
        )
        let context = try SelectionContext(
            scope: firstScope,
            selectedApplications: [source],
            configurationRevision: fixture.configurationRevision,
            generations: firstGenerations,
            interactionPolicy: .foreground,
            deadline: fixture.deadline
        )
        assertFailure(.staleGeneration) {
            try context.validate(
                currentScope: secondScope,
                currentSelections: [source],
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: secondGenerations,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.now
            )
        }
    }

    func testSelectionContextPreservesAccountAndTeamOwnershipForTheSameInstalledSlot() throws {
        let fixture = try Fixture()
        let accountA = AccountID(Fixture.uuid(91))
        let accountB = AccountID(Fixture.uuid(92))
        let team = AppleTeamID("TEAM-001")
        let scopeA = try Scope(
            installationID: fixture.installationID,
            accountID: accountA,
            teamID: team,
            deviceID: fixture.deviceID,
            appID: .installed(fixture.installedKey)
        )
        let scopeB = try Scope(
            installationID: fixture.installationID,
            accountID: accountB,
            teamID: team,
            deviceID: fixture.deviceID,
            appID: .installed(fixture.installedKey)
        )
        let generationsA = ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            session: SessionGeneration(rawValue: 1),
            team: TeamGeneration(rawValue: 1),
            device: DeviceGeneration(rawValue: 2)
        )
        let generationsB = ContextGenerations(
            account: AccountGeneration(rawValue: 2),
            session: SessionGeneration(rawValue: 2),
            team: TeamGeneration(rawValue: 1),
            device: DeviceGeneration(rawValue: 2)
        )
        let selected = ApplicationSelection.installed(
            id: fixture.installedID,
            key: fixture.installedKey,
            revision: fixture.revision
        )
        let contextA = try SelectionContext(
            scope: scopeA,
            selectedApplications: [selected],
            configurationRevision: fixture.configurationRevision,
            generations: generationsA,
            interactionPolicy: .foreground,
            deadline: fixture.deadline
        )
        let contextB = try SelectionContext(
            scope: scopeB,
            selectedApplications: [selected],
            configurationRevision: fixture.configurationRevision,
            generations: generationsB,
            interactionPolicy: .foreground,
            deadline: fixture.deadline
        )
        XCTAssertNotEqual(contextA, contextB)
        assertFailure(.staleGeneration) {
            try contextA.validate(
                currentScope: scopeB,
                currentSelections: [selected],
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: generationsB,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.now
            )
        }
    }

    func testBatchSelectionCanPreserveDistinctCatalogSourceIdentities() throws {
        let fixture = try Fixture()
        let batchScope = try Scope(
            installationID: fixture.installationID,
            deviceID: fixture.deviceID
        )
        let firstSource = SourceID(Fixture.uuid(97))
        let secondSource = SourceID(Fixture.uuid(98))
        let selections: [ApplicationSelection] = [
            .catalog(
                key: SourceApplicationKey(sourceID: firstSource, originalBundleID: OriginalBundleID("org.alpha.app")),
                releaseID: nil
            ),
            .catalog(
                key: SourceApplicationKey(sourceID: secondSource, originalBundleID: OriginalBundleID("org.beta.app")),
                releaseID: nil
            )
        ]
        let context = try SelectionContext(
            scope: batchScope,
            selectedApplications: selections,
            configurationRevision: fixture.configurationRevision,
            generations: fixture.generations,
            interactionPolicy: .foreground,
            deadline: fixture.deadline
        )
        XCTAssertEqual(context.selectedApplications.count, 2)
        XCTAssertEqual(Set(context.selectedApplications.compactMap(\.sourceApplicationKey).map(\.sourceID)), [firstSource, secondSource])
    }

    func testSelectionAndPlanValidationNormalizeCancellationToTypedFailure() async throws {
        let fixture = try Fixture()
        let task = Task { () throws -> Void in
            withUnsafeCurrentTask { $0?.cancel() }
            try fixture.selection.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                at: fixture.now
            )
        }
        do {
            try await task.value
            XCTFail("Cancelled owner work must stop before an effect can be admitted.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
            XCTAssertEqual((error as? Failure)?.effectCertainty, .cancelled)
        }
    }

    func testAppPlanRequiresTheAcceptedCommandOwnerAndQualifiedCapabilities() throws {
        let fixture = try Fixture()
        let plan = try fixture.appPlan()
        XCTAssertEqual(plan.command.operationKind, .remove)
        XCTAssertEqual(plan.capabilityRequirements.allOf, [.appRemove, .installedAppQuery])
        XCTAssertEqual(plan.identity.operationID, fixture.operationID)

        assertFailure(.invalidInput) {
            _ = try AppPlan(
                command: .install,
                selection: fixture.selection,
                operationPlan: fixture.operationPlan,
                attemptID: fixture.attemptID,
                expectedInstalledApplications: [fixture.expectation],
                capabilitySnapshots: fixture.capabilitySnapshots,
                issuedAt: fixture.now
            )
        }

        let expiringPlan = try AppPlan(
            command: .remove,
            selection: fixture.selection,
            operationPlan: fixture.operationPlan,
            attemptID: fixture.attemptID,
            expectedInstalledApplications: [fixture.expectation],
            capabilitySnapshots: fixture.capabilitySnapshots.map {
                try! fixture.capability($0.capability, expiry: 50)
            },
            issuedAt: fixture.now
        )
        assertFailure(.staleGeneration) {
            try expiringPlan.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.installedID: fixture.revision],
                consumedDecisionIDs: [],
                at: MonotonicInstant(uptimeNanoseconds: 50)
            )
        }
        assertFailure(.invalidInput) {
            _ = try AppPlan(
                command: .remove,
                selection: fixture.selection,
                operationPlan: fixture.operationPlan,
                attemptID: fixture.attemptID,
                expectedInstalledApplications: [fixture.expectation],
                capabilitySnapshots: fixture.capabilitySnapshots.map {
                    try! fixture.capability($0.capability, status: .sourceAvailable)
                },
                issuedAt: fixture.now
            )
        }
        assertFailure(.invalidInput) {
            _ = try AppPlan(
                command: .install,
                selection: fixture.selection,
                operationPlan: fixture.operationPlan,
                attemptID: fixture.attemptID,
                expectedInstalledApplications: [fixture.expectation],
                capabilitySnapshots: fixture.capabilitySnapshots,
                issuedAt: fixture.now
            )
        }
    }

    func testAppPlanRevalidatesAttemptBoundApprovalAndDeadline() throws {
        let fixture = try Fixture()
        let request = try DecisionRequest(
            id: Fixture.decisionID(1),
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            generations: fixture.generations,
            deadline: fixture.deadline,
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .approve
        )
        let approval = try AppDecisionApproval(request: request, answer: answer)
        XCTAssertEqual(try approval.validate(
            context: fixture.selection,
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            consumedDecisionIDs: [],
            at: fixture.now
        ), .approve)
        assertFailure(.deadlineExceeded) {
            _ = try approval.validate(
                context: fixture.selection,
                operationID: fixture.operationID,
                attemptID: fixture.attemptID,
                consumedDecisionIDs: [],
                at: fixture.deadline.instant
            )
        }
        assertFailure(.invalidInput) {
            _ = try approval.validate(
                context: fixture.selection,
                operationID: fixture.operationID,
                attemptID: fixture.attemptID,
                consumedDecisionIDs: [request.id],
                at: fixture.now
            )
        }

        let wrongAttemptAnswer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: Fixture.attemptID(81),
            generations: request.generations,
            choice: .approve
        )
        XCTAssertThrowsError(try AppDecisionApproval(request: request, answer: wrongAttemptAnswer)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testInstalledStateSnapshotRetainsLastGoodRecordOnAbsentOrUnknownReadback() throws {
        let fixture = try Fixture()
        let absent = try AppInstalledStateSnapshot(
            operationID: fixture.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            key: fixture.installedKey,
            presence: .absent,
            currentRecord: nil,
            lastKnownGoodRecord: fixture.record,
            observedAt: Date(timeIntervalSince1970: 20),
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        XCTAssertNil(absent.currentRecord)
        XCTAssertEqual(absent.lastKnownGoodRecord, fixture.record)

        let unknown = try AppInstalledStateSnapshot(
            operationID: fixture.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            key: fixture.installedKey,
            presence: .unknown,
            currentRecord: nil,
            lastKnownGoodRecord: fixture.record,
            observedAt: Date(timeIntervalSince1970: 21),
            evidence: RedactedEvidence(level: .claim)
        )
        XCTAssertEqual(unknown.lastKnownGoodRecord?.revision, fixture.revision)
    }

    func testOperationResultRejectsWrongOwnerAndDoesNotPromoteUnknownEffectsToSuccess() throws {
        let fixture = try Fixture()
        let plan = try fixture.appPlan()
        let recoverySnapshot = fixture.operationSnapshot(state: .recoveryRequired, certainty: .unknown)
        let unknownReadback = try AppInstalledStateSnapshot(
            operationID: fixture.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            key: fixture.installedKey,
            presence: .unknown,
            currentRecord: nil,
            lastKnownGoodRecord: fixture.record,
            observedAt: Date(timeIntervalSince1970: 22),
            evidence: RedactedEvidence(level: .serviceAcknowledged)
        )
        let result = try AppOperationResult(
            plan: plan,
            operation: recoverySnapshot,
            applications: [unknownReadback],
            effectReceipts: []
        )
        XCTAssertFalse(result.isConfirmedSuccess)
        XCTAssertEqual(result.applications[0].lastKnownGoodRecord, fixture.record)

        let backupPlan = try fixture.makeOperationPlan(kind: .backup)
        let backupSnapshot = try OperationSnapshot(plan: backupPlan, attemptID: fixture.attemptID)
        assertFailure(.userRejected) {
            _ = try AppOperationResult(
                plan: plan,
                operation: backupSnapshot,
                applications: [],
                effectReceipts: []
            )
        }

        let wrongAttempt = try OperationSnapshot(
            plan: fixture.operationPlan,
            attemptID: Fixture.attemptID(88)
        )
        assertFailure(.staleGeneration) {
            _ = try AppOperationResult(
                plan: plan,
                operation: wrongAttempt,
                applications: [],
                effectReceipts: []
            )
        }

        let partialOperation = fixture.operationSnapshot(state: .recoveryRequired, certainty: .partial)
        let partialReadback = try AppInstalledStateSnapshot(
            operationID: fixture.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            key: fixture.installedKey,
            presence: .present,
            currentRecord: fixture.record,
            lastKnownGoodRecord: fixture.record,
            observedAt: Date(timeIntervalSince1970: 23),
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        let partialResult = try AppOperationResult(
            plan: plan,
            operation: partialOperation,
            applications: [partialReadback],
            effectReceipts: []
        )
        XCTAssertFalse(partialResult.isConfirmedSuccess)
    }

    func testDescriptionsRedactIdentityAndProtectedReferences() throws {
        let fixture = try Fixture()
        XCTAssertTrue(fixture.expectation.description.contains("redacted"))
        XCTAssertTrue(fixture.record.description.contains("redacted"))
        XCTAssertTrue(fixture.selection.description.contains("redacted"))
        XCTAssertTrue(try fixture.appPlan().description.contains("redacted"))
        XCTAssertFalse(fixture.expectation.description.contains(fixture.effectiveBundleID.rawValue))

        let accountTeam: AccountTeamKey? = nil
        let signer = InstalledSignerReference(
            identityID: IdentityID(Fixture.uuid(93)),
            signingKey: SigningIdentityKey(
                certificateID: CertificateID(digest: Fixture.digest(94)),
                keyID: KeyID(Fixture.uuid(95)),
                publicKeyFingerprint: PublicKeyFingerprint(digest: Fixture.digest(96)),
                accountTeam: accountTeam
            )
        )
        XCTAssertTrue(signer.description.contains("protected reference"))
        XCTAssertFalse(signer.description.contains(signer.signingKey.keyID.rawValue.uuidString))
    }

    func testExternalConformerUsesSharedCommittedObservationAndRecoveryContracts() async throws {
        let fixture = try Fixture()
        let port: any AppManagementPort = try fixture.externalPort()
        let plan = try await port.prepare(.remove, context: fixture.selection)
        let handle = try await port.submit(plan, idempotencyKey: fixture.requestID)
        XCTAssertEqual(handle.operationID, fixture.operationID)

        let stream = try await port.events(fixture.operationID, after: EventSequence(rawValue: 0))
        var events: [CommittedOperationEvent] = []
        for try await event in stream { events.append(event) }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].owner, .appManagement)
        XCTAssertEqual(events[0].validatedAttemptID, fixture.attemptID)

        let recovery = try await port.reconcile(fixture.operationID)
        let authorization = try RecoveryAuthorization(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000099")!,
            plan: recovery,
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 150)),
            authorizedAt: fixture.now
        )
        let recovered = try await port.recover(recovery, authorization: authorization)
        XCTAssertEqual(recovered.operationID, fixture.operationID)
        let current = try await port.snapshot(fixture.operationID)
        let wrongAttemptSnapshot = try OperationSnapshot(plan: current.plan, attemptID: Fixture.attemptID(87))
        assertFailure(.staleGeneration) {
            try authorization.validate(
                plan: recovery,
                snapshot: wrongAttemptSnapshot,
                currentScope: current.scope,
                currentGenerations: current.generations,
                at: fixture.now
            )
        }
        let cancellation = try await port.cancel(fixture.operationID)
        XCTAssertEqual(cancellation, .accepted)
        let afterCancellation = try await port.snapshot(fixture.operationID)
        XCTAssertEqual(afterCancellation.state, .recoveryRequired)
        XCTAssertTrue(afterCancellation.hasUnresolvedEffects)
        XCTAssertEqual(afterCancellation.effectCertainty, .unknown)
    }

    func testCommittedObservationConstructionRejectsCancelledPublisher() async throws {
        let fixture = try Fixture()
        let before = fixture.operationSnapshot()
        let evidence = OperationPlanAdmissionEvidence(
            requestID: fixture.requestID,
            version: fixture.operationPlan.version,
            disposition: .accepted,
            at: fixture.now
        )
        let event = OperationEvent(
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            expectedRevision: EventSequence(rawValue: 0),
            payload: .transition(to: .queued, evidence: .planAdmitted(evidence))
        )
        let committed = try OperationReducer().reduce(before, event)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try CommittedOperationEvent(before: before, event: event, committedSnapshot: committed)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled event publication must not escape as a committed observation.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
    }

    private func assertFailure(
        _ code: FailureCode,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual(($0 as? Failure)?.code, code, file: file, line: line)
        }
    }

    private func requireSendable<T: Sendable>(_ type: T.Type) {}

    private func isCodable<T>(_ type: T.Type) -> Bool {
        type is any Codable.Type
    }

    private struct Fixture {
        let installationID = Fixture.installationID(1)
        let deviceID = Fixture.deviceID(2)
        let installedID = Fixture.installedID(3)
        let operationID = Fixture.operationID(4)
        let attemptID = Fixture.attemptID(5)
        let requestID = Fixture.requestID(6)
        let effectiveBundleID = EffectiveBundleID("org.example.byStoreTest")
        let originalBundleID = OriginalBundleID("org.example.sourceApp")
        let revision = try! InstalledApplicationRevision(rawValue: 4)
        let now = MonotonicInstant(uptimeNanoseconds: 10)
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
        let configurationRevision = ConfigurationRevision(rawValue: 7)
        let generations = ContextGenerations(device: DeviceGeneration(rawValue: 2))
        let scope: Scope
        let installedKey: InstalledApplicationKey
        let selection: SelectionContext
        let operationPlan: OperationPlan
        let expectation: InstalledApplicationExpectation
        let record: InstalledApplicationRecord
        let capabilitySnapshots: [CapabilitySnapshot]

        init() throws {
            let localInstalledKey = InstalledApplicationKey(deviceID: deviceID, effectiveBundleID: effectiveBundleID)
            let localScope = try Scope(
                installationID: installationID,
                deviceID: deviceID,
                appID: .installed(localInstalledKey)
            )
            let selected = ApplicationSelection.installed(id: installedID, key: localInstalledKey, revision: revision)
            let localSelection = try SelectionContext(
                scope: localScope,
                selectedApplications: [selected],
                configurationRevision: configurationRevision,
                generations: generations,
                interactionPolicy: .foreground,
                deadline: deadline
            )
            let localOperationPlan = try Self.makeOperationPlan(
                kind: .remove,
                scope: localScope,
                operationID: operationID,
                requestID: requestID,
                configurationRevision: configurationRevision,
                generations: generations,
                deadline: deadline
            )
            let localExpectation = try InstalledApplicationExpectation(
                installedApplicationID: installedID,
                key: localInstalledKey,
                revision: revision,
                originalMainBundleID: originalBundleID,
                signer: nil,
                extensionBundleIDs: []
            )
            let localRecord = try InstalledApplicationRecord(
                installedApplicationID: installedID,
                key: localInstalledKey,
                revision: revision,
                scope: localScope,
                mainBundlePath: try BundleRelativePath(rawValue: "Payload/App.app"),
                originalMainBundleID: originalBundleID,
                extensions: [],
                profileBindings: [],
                version: "1.2.3",
                build: "42",
                installedAt: Date(timeIntervalSince1970: 1),
                activity: .active,
                evidence: RedactedEvidence(level: .independentlyObserved)
            )
            let localCapabilities = try [
                Self.makeCapability(.appRemove, deviceID: deviceID, generations: generations),
                Self.makeCapability(.installedAppQuery, deviceID: deviceID, generations: generations)
            ]

            installedKey = localInstalledKey
            scope = localScope
            selection = localSelection
            operationPlan = localOperationPlan
            expectation = localExpectation
            record = localRecord
            capabilitySnapshots = localCapabilities
        }

        func appPlan() throws -> AppPlan {
            try AppPlan(
                command: .remove,
                selection: selection,
                operationPlan: operationPlan,
                attemptID: attemptID,
                expectedInstalledApplications: [expectation],
                capabilitySnapshots: capabilitySnapshots,
                issuedAt: now
            )
        }

        func operationSnapshot(
            state: OperationState = .created,
            certainty: EffectCertainty? = nil
        ) -> OperationSnapshot {
            var snapshot = try! OperationSnapshot(plan: operationPlan, attemptID: attemptID)
            if state == .recoveryRequired {
                let event = OperationEvent(
                    operationID: operationID,
                    attemptID: attemptID,
                    expectedRevision: snapshot.revision,
                    payload: .transition(
                        to: .queued,
                        evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                            requestID: requestID,
                            version: operationPlan.version,
                            disposition: .accepted,
                            at: now
                        ))
                    )
                )
                snapshot = try! OperationReducer().reduce(snapshot, event)
                if let certainty {
                    snapshot = recoveryRequiredSnapshot(from: snapshot, certainty: certainty)
                }
            }
            return snapshot
        }

        func makeOperationPlan(kind: OperationKind) throws -> OperationPlan {
            try Self.makeOperationPlan(
                kind: kind,
                scope: scope,
                operationID: operationID,
                requestID: requestID,
                configurationRevision: configurationRevision,
                generations: generations,
                deadline: deadline
            )
        }

        static func makeOperationPlan(
            kind: OperationKind,
            scope: Scope,
            operationID: OperationID,
            requestID: RequestID,
            configurationRevision: ConfigurationRevision,
            generations: ContextGenerations,
            deadline: MonotonicDeadline
        ) throws -> OperationPlan {
            let context = try FrozenContext(
                operationID: operationID,
                scope: scope,
                configurationRevision: configurationRevision,
                generations: generations,
                deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 200)),
                interactionPolicy: .foreground
            )
            return try OperationPlan(
                kind: kind,
                context: context,
                requestID: requestID,
                version: OperationPlanVersion(revision: 1, digest: Self.digest(9)),
                deadline: deadline
            )
        }

        func capability(
            _ capability: DeviceCapability,
            status: CapabilityStatus = .qualified(Fixture.observationID(10)),
            expiry: UInt64 = 200
        ) throws -> CapabilitySnapshot {
            try Self.makeCapability(capability, status: status, expiry: expiry, deviceID: deviceID, generations: generations)
        }

        static func makeCapability(
            _ capability: DeviceCapability,
            status: CapabilityStatus = .qualified(Fixture.observationID(10)),
            expiry: UInt64 = 200,
            deviceID: DeviceID,
            generations: ContextGenerations
        ) throws -> CapabilitySnapshot {
            let backend = try DeviceBackendRevision(identifier: "synthetic", revision: "r1")
            let key = try CapabilityKey(
                backend: backend,
                artifactDigest: Self.digest(11),
                osBuild: "21A1",
                deviceFamily: "iPhone",
                protocolKind: .lockdown,
                route: .usb,
                service: DeviceServiceID("installation_proxy"),
                featureVariant: "synthetic"
            )
            return try CapabilitySnapshot(
                target: deviceID,
                capability: capability,
                key: key,
                status: status,
                generations: generations,
                observedAt: MonotonicInstant(uptimeNanoseconds: 1),
                expiresAt: MonotonicInstant(uptimeNanoseconds: expiry)
            )
        }

        func externalPort() throws -> ExternalAppManagementFake {
            let queued = try committedQueuedSnapshot()
            let admission = OperationPlanAdmissionEvidence(
                requestID: requestID,
                version: operationPlan.version,
                disposition: .accepted,
                at: now
            )
            let before = operationSnapshot()
            let event = OperationEvent(
                operationID: operationID,
                attemptID: attemptID,
                expectedRevision: before.revision,
                payload: .transition(to: .queued, evidence: .planAdmitted(admission))
            )
            let committedEvent = try CommittedOperationEvent(before: before, event: event, committedSnapshot: queued)
            let recoverySnapshot = recoveryRequiredSnapshot(from: queued)
            let unresolvedEffects = Set(recoverySnapshot.effects.filter(\.isUnresolved).map { $0.intent.effectID })
            let recovery = try RecoveryPlan(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000098")!,
                snapshot: recoverySnapshot,
                currentScope: scope,
                currentGenerations: generations,
                action: .reconcileEffects,
                effectIDs: unresolvedEffects,
                expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 180)),
                issuedAt: now
            )
            return ExternalAppManagementFake(
                plan: try appPlan(),
                snapshot: recoverySnapshot,
                event: committedEvent,
                recoveryPlan: recovery,
                now: now
            )
        }

        private func committedQueuedSnapshot() throws -> OperationSnapshot {
            let before = operationSnapshot()
            let event = OperationEvent(
                operationID: operationID,
                attemptID: attemptID,
                expectedRevision: before.revision,
                payload: .transition(
                    to: .queued,
                    evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                        requestID: requestID,
                        version: operationPlan.version,
                        disposition: .accepted,
                        at: now
                    ))
                )
            )
            return try OperationReducer().reduce(before, event)
        }

        private func recoveryRequiredSnapshot(
            from queued: OperationSnapshot,
            certainty: EffectCertainty = .unknown
        ) -> OperationSnapshot {
            let input = OperationEffectIntent(
                operationID: operationID,
                effectID: Fixture.effectID(12),
                attemptID: attemptID,
                planVersion: operationPlan.version,
                kind: .deviceRemove,
                scope: scope,
                generations: generations,
                subjectIDs: [.installedApplication(installedKey)],
                deadline: deadline,
                requiresObservation: true
            )
            let unknownEffect = OperationEffect(
                intent: input,
                status: certainty == .unknown ? .unknown : .acknowledged,
                certainty: certainty,
                receipt: nil,
                observation: nil
            )
            return OperationSnapshot(
                plan: operationPlan,
                attemptID: attemptID,
                revision: EventSequence(rawValue: 3),
                state: .recoveryRequired,
                phase: .observing,
                progress: try! OperationProgress(
                    completedUnits: 0,
                    totalUnits: nil,
                    sequence: EventSequence(rawValue: 0)
                ),
                effects: [unknownEffect],
                cancellationRequested: false,
                failure: nil,
                completion: nil,
                waitingPrerequisite: nil,
                recoveryReason: .commitOutcomeUnknown,
                executionMode: .observationOnly,
                retryOf: nil
            )
        }

        static func digest(_ value: UInt8) -> SHA256Digest {
            try! SHA256Digest(bytes: Data(repeating: value, count: 32))
        }

        static func uuid(_ value: UInt8) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012llx", UInt64(value)))!
        }

        static func installationID(_ value: UInt8) -> InstallationID { InstallationID(uuid(value)) }
        static func deviceID(_ value: UInt8) -> DeviceID { DeviceID(uuid(value)) }
        static func installedID(_ value: UInt8) -> InstalledAppID { InstalledAppID(uuid(value)) }
        static func operationID(_ value: UInt8) -> OperationID { OperationID(uuid(value)) }
        static func attemptID(_ value: UInt8) -> AttemptID { AttemptID(uuid(value)) }
        static func requestID(_ value: UInt8) -> RequestID { RequestID(uuid(value)) }
        static func observationID(_ value: UInt8) -> ObservationID { ObservationID(uuid(value)) }
        static func effectID(_ value: UInt8) -> EffectID { EffectID(uuid(value)) }
        static func decisionID(_ value: UInt8) -> DecisionID { DecisionID(uuid(value)) }
    }
}

private actor ExternalAppManagementFake: AppManagementPort {
    private let plan: AppPlan
    private let operationSnapshot: OperationSnapshot
    private let committedEvent: CommittedOperationEvent
    private let recoveryPlan: RecoveryPlan
    private let now: MonotonicInstant

    init(
        plan: AppPlan,
        snapshot: OperationSnapshot,
        event: CommittedOperationEvent,
        recoveryPlan: RecoveryPlan,
        now: MonotonicInstant
    ) {
        self.plan = plan
        operationSnapshot = snapshot
        committedEvent = event
        self.recoveryPlan = recoveryPlan
        self.now = now
    }

    func prepare(_ command: AppCommand, context: SelectionContext) async throws -> AppPlan {
        guard plan.command == command, plan.selection == context else {
            throw Failure(
                classification: FailureClassification(
                    domain: .authorization,
                    code: .staleGeneration,
                    phase: .validating,
                    retry: .newAttempt,
                    effectCertainty: .unavailable,
                    recoveryAction: .startNewAttempt
                ),
                operationID: plan.operationID,
                attemptID: plan.attemptID,
                scope: context.scope
            )
        }
        return plan
    }

    func submit(_ plan: AppPlan, idempotencyKey: RequestID) async throws -> OperationHandle {
        guard plan == self.plan, idempotencyKey == self.plan.operationPlan.requestID else {
            throw Failure(
                classification: FailureClassification(
                    domain: .authorization,
                    code: .invalidInput,
                    phase: .validating,
                    retry: .never,
                    effectCertainty: .unavailable,
                    recoveryAction: .none
                ),
                operationID: plan.operationID,
                attemptID: plan.attemptID,
                scope: plan.selection.scope
            )
        }
        return OperationHandle(operationID: plan.operationID, cursor: operationSnapshot.revision)
    }

    func recover(_ plan: RecoveryPlan, authorization: RecoveryAuthorization) async throws -> OperationHandle {
        try authorization.validate(
            plan: plan,
            snapshot: operationSnapshot,
            currentScope: operationSnapshot.scope,
            currentGenerations: operationSnapshot.generations,
            at: now
        )
        return OperationHandle(operationID: plan.operationID, cursor: operationSnapshot.revision)
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        guard id == operationSnapshot.operationID else {
            throw Failure(
                classification: FailureClassification(
                    domain: .application,
                    code: .invalidInput,
                    phase: .observing,
                    retry: .never,
                    effectCertainty: .unavailable,
                    recoveryAction: .none
                )
            )
        }
        return operationSnapshot
    }

    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        guard id == operationSnapshot.operationID,
              after.rawValue < committedEvent.committedRevision.rawValue else {
            throw Failure(
                classification: FailureClassification(
                    domain: .application,
                    code: .staleGeneration,
                    phase: .observing,
                    retry: .newAttempt,
                    effectCertainty: .unavailable,
                    recoveryAction: .startNewAttempt
                ),
                operationID: operationSnapshot.operationID,
                attemptID: operationSnapshot.attemptID,
                scope: operationSnapshot.scope
            )
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(committedEvent)
            continuation.finish()
        }
    }

    func cancel(_ id: OperationID) async throws -> CancelDisposition {
        guard id == operationSnapshot.operationID else {
            throw Failure(
                classification: FailureClassification(
                    domain: .application,
                    code: .invalidInput,
                    phase: .validating,
                    retry: .never,
                    effectCertainty: .unavailable,
                    recoveryAction: .none
                )
            )
        }
        return .accepted
    }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        guard id == operationSnapshot.operationID else {
            throw Failure(
                classification: FailureClassification(
                    domain: .application,
                    code: .invalidInput,
                    phase: .observing,
                    retry: .never,
                    effectCertainty: .unavailable,
                    recoveryAction: .none
                )
            )
        }
        return recoveryPlan
    }
}
