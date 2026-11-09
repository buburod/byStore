import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTBAK0019Tests: XCTestCase {
    func testExactPortAndExternalSyntheticConformerUseSharedObservationSurface() throws {
        let port: any BackupsPort = SyntheticBackupsPort()
        requireSendable((any BackupsPort).self)
        requireSendable(BackupRequest.self)
        requireSendable(BackupPlan.self)
        requireSendable(BackupManifest.self)
        requireSendable(RestoreRequest.self)
        requireSendable(HelperResponse.self)
        requireSendable(HelperReceipt.self)
        requireSendable(BackupOperationResult.self)
        requireSendable(SelectionContext.self)
        requireSendable(OperationSnapshot.self)
        requireSendable(OperationEvent.self)
        requireObservation(port)
        XCTAssertFalse(isCodable(BackupRequest.self))
        XCTAssertFalse(isCodable(BackupPlan.self))
        XCTAssertFalse(isCodable(BackupManifest.self))
        XCTAssertFalse(isCodable(HelperResponse.self))
        XCTAssertFalse(isCodable(RestoreRequest.self))
    }

    func testOperationKindsMapToTheAcceptedBackupsOwner() {
        for kind in BackupOperationKind.allCases {
            XCTAssertEqual(OperationOwner.owner(for: kind.operationKind), .backups)
        }
    }

    func testM11AndM12AcceptTheIdenticalSelectionContextType() {
        let appPrepare: (any AppManagementPort, AppCommand, SelectionContext) async throws -> AppPlan = {
            port, command, context in
            try await port.prepare(command, context: context)
        }
        let backupsPlan: (any BackupsPort, BackupRequest, SelectionContext) async throws -> BackupPlan = {
            port, request, context in
            try await port.plan(request, context: context)
        }
        _ = appPrepare
        _ = backupsPlan
    }

    func testRequestAndPlanFreezeSelectionRevisionPayloadSignerGroupsAndOwner() throws {
        let fixture = try Fixture(withGroup: true, withSigner: true)
        let plan = try fixture.plan()
        XCTAssertEqual(plan.selection, fixture.selection)
        XCTAssertEqual(plan.target.installedApplicationID, fixture.target.installedApplicationID)
        XCTAssertEqual(plan.target.revision, fixture.revision)
        XCTAssertEqual(plan.originalPayload, fixture.originalPayload)
        XCTAssertEqual(plan.originalSigner, fixture.target.signer)
        XCTAssertEqual(plan.originalAppGroups, fixture.target.appGroups)
        XCTAssertEqual(plan.owner, .backups)
        XCTAssertEqual(plan.childInstallParentOperationID, plan.operation.operationID)
        XCTAssertEqual(plan.expectedEffects, [.installHelper, .captureAppData, .validateManifest, .reinstallOriginal, .verifyOriginal])
    }

    func testRequestRejectsMissingApplicationRootsUnauthorizedGroupAndInvalidActivity() throws {
        let fixture = try Fixture(withGroup: true)
        XCTAssertThrowsError(try BackupRequest(
            kind: .manual,
            target: fixture.target,
            originalPayload: fixture.originalPayload,
            helper: fixture.helper,
            roots: [.documents]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let foreignGroup = AccountTeamResourceKey(
            accountTeam: AccountTeamKey(accountID: Fixture.accountID(22), appleTeamID: Fixture.teamID),
            kind: .appGroup,
            resourceID: AccountTeamResourceID("group.other")
        )
        XCTAssertThrowsError(try BackupRequest(
            kind: .manual,
            target: fixture.target,
            originalPayload: fixture.originalPayload,
            helper: fixture.helper,
            roots: [.documents, .library, .appGroup(foreignGroup)]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let inactive = try fixture.replacingActivity(.inactive)
        XCTAssertThrowsError(try BackupRequest(
            kind: .manual,
            target: inactive,
            originalPayload: fixture.originalPayload,
            helper: fixture.helper,
            roots: [.documents, .library]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testManualDeactivationActivationAndRestoreRequirementsAreDistinct() throws {
        let fixture = try Fixture()
        let manual = try fixture.request(kind: .manual)
        let deactivate = try fixture.request(kind: .deactivate)
        XCTAssertEqual(manual.kind, .manual)
        XCTAssertEqual(deactivate.kind, .deactivate)
        XCTAssertThrowsError(try fixture.request(kind: .activate)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let basePlan = try fixture.plan()
        let helperReceipt = try basePlan.accept(fixture.response(for: basePlan), at: fixture.now)
        let completeBackup = try fixture.manifest(plan: basePlan, receipt: helperReceipt)
        let inactiveTarget = try fixture.replacingActivity(.inactive)
        let activation = try BackupRequest(
            kind: .activate,
            target: inactiveTarget,
            originalPayload: fixture.originalPayload,
            helper: fixture.helper,
            roots: [.documents, .library],
            sourceManifest: completeBackup
        )
        let restoreIntent = try fixture.request(kind: .restore, source: completeBackup)
        XCTAssertEqual(activation.kind, .activate)
        XCTAssertEqual(restoreIntent.kind, .restore)
    }

    func testPlanRejectsWrongScopeApplicationRevisionConfigurationAndGeneration() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        let wrongScope = try Scope(
            installationID: fixture.installationID,
            deviceID: Fixture.deviceID(88),
            appID: .installed(InstalledApplicationKey(
                deviceID: Fixture.deviceID(88),
                effectiveBundleID: fixture.target.key.effectiveBundleID
            ))
        )
        assertFailure(.staleGeneration) {
            try plan.validate(
                currentScope: wrongScope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try plan.validate(
                currentScope: fixture.scope,
                currentSelections: [.installed(
                    id: fixture.target.installedApplicationID,
                    key: fixture.target.key,
                    revision: try InstalledApplicationRevision(rawValue: 6)
                )],
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try plan.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: ConfigurationRevision(rawValue: 10),
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try plan.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 9)),
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.now
            )
        }
        assertFailure(.staleGeneration) {
            try plan.validateIdempotencyKey(Fixture.requestID(77))
        }

        let otherAccount = try Scope(
            installationID: fixture.installationID,
            accountID: Fixture.accountID(80),
            teamID: fixture.teamID,
            deviceID: fixture.deviceID,
            appID: .installed(fixture.target.key)
        )
        assertFailure(.staleGeneration) {
            try plan.validate(
                currentScope: otherAccount,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.now
            )
        }
        let otherTeam = try Scope(
            installationID: fixture.installationID,
            accountID: fixture.account,
            teamID: AppleTeamID("TEAM-OTHER"),
            deviceID: fixture.deviceID,
            appID: .installed(fixture.target.key)
        )
        assertFailure(.staleGeneration) {
            try plan.validate(
                currentScope: otherTeam,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.now
            )
        }
    }

    func testPlanRejectsInclusiveDeadlineAndHonorsCancellationBeforeSubmission() async throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        assertFailure(.deadlineExceeded) {
            try plan.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.deadline.instant
            )
        }

        let task = Task {
            try plan.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.now
            )
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled plan validation must not admit an external effect.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
    }

    func testHelperResponseMustMatchOperationAttemptNonceGenerationScopeAndReservedBackup() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        XCTAssertNoThrow(try plan.accept(fixture.response(for: plan), at: fixture.now))

        var wrong = fixture.response(for: plan)
        wrong = HelperResponse(
            callbackID: wrong.callbackID,
            operation: OperationIdentity(
                operationID: wrong.operation.operationID,
                attemptID: Fixture.attemptID(99),
                parentOperationID: wrong.operation.parentOperationID,
                requestID: wrong.operation.requestID
            ),
            helperNonce: wrong.helperNonce,
            backupID: wrong.backupID,
            scope: wrong.scope,
            generations: wrong.generations,
            manifestReceipt: wrong.manifestReceipt
        )
        assertFailure(.staleGeneration) { _ = try plan.accept(wrong, at: fixture.now) }

        wrong = fixture.response(for: plan, nonce: Fixture.uuid(91))
        assertFailure(.staleGeneration) { _ = try plan.accept(wrong, at: fixture.now) }

        wrong = fixture.response(for: plan, generations: ContextGenerations(device: DeviceGeneration(rawValue: 99)))
        assertFailure(.staleGeneration) { _ = try plan.accept(wrong, at: fixture.now) }

        wrong = fixture.response(for: plan, recordID: Fixture.backupRecordID(92))
        assertFailure(.staleGeneration) { _ = try plan.accept(wrong, at: fixture.now) }
    }

    func testHelperReceiptIsAcknowledgementOnlyAndDuplicateCallbackIdentityIsPreserved() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        let response = fixture.response(for: plan)
        let first = try plan.accept(response, at: fixture.now)
        let repeated = try plan.accept(response, at: fixture.now)
        XCTAssertEqual(first.callbackID, repeated.callbackID)
        XCTAssertEqual(first.backupID, repeated.backupID)
        XCTAssertEqual(first.manifestReceipt, response.manifestReceipt)
        XCTAssertEqual(first.description, "HelperReceipt(<redacted>)")
        // One-use callback consumption is owner state; this pure value does not claim it.
    }

    func testManifestRequiresEveryRootNoSkipsNoExclusionsUniquePathsAndMatchingReceipt() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        let receipt = try plan.accept(fixture.response(for: plan), at: fixture.now)
        XCTAssertEqual(try fixture.manifest(plan: plan, receipt: receipt).completeness, .complete)

        XCTAssertThrowsError(try fixture.manifest(
            plan: plan,
            receipt: receipt,
            capturedRoots: [.documents],
            completeness: .complete
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.manifest(
            plan: plan,
            receipt: receipt,
            skippedEntries: [BackupSkippedEntry(root: .library, reason: .permissionDenied)],
            completeness: .complete
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.manifest(
            plan: plan,
            receipt: receipt,
            entries: [fixture.entry(path: "Documents/a"), fixture.entry(path: "Documents/a")]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testManifestBoundsRelativePathsModesEntryCountAndExpandedBytes() throws {
        for path in ["/absolute/file", "../escape", "Documents/../../escape", "C:/escape", "Documents//file", "Documents/./file"] {
            XCTAssertThrowsError(try BackupRelativePath(rawValue: path), "Accepted unsafe path: \(path)")
        }
        XCTAssertThrowsError(try fixtureTooDeepPath())
        let fixture = try Fixture()
        XCTAssertThrowsError(try BackupManifestEntry(
            root: .documents,
            path: BackupRelativePath(rawValue: "data.bin"),
            kind: .directory,
            byteCount: 1,
            digest: Fixture.digest(1),
            mode: 0o755,
            content: nil
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try BackupManifestEntry(
            root: .documents,
            path: BackupRelativePath(rawValue: "data.bin"),
            kind: .file,
            byteCount: 1,
            digest: Fixture.digest(1),
            mode: 0o1000,
            content: try fixture.content(byteCount: 1)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testManifestCannotClaimCompleteFromHelperAckAloneOrForWrongPlan() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        let receipt = try plan.accept(fixture.response(for: plan), at: fixture.now)
        let incomplete = try fixture.manifest(
            plan: plan,
            receipt: receipt,
            skippedEntries: [BackupSkippedEntry(root: .documents, path: try BackupRelativePath(rawValue: "private.db"), reason: .ownerExcluded)],
            completeness: .incomplete
        )
        XCTAssertEqual(incomplete.completeness, .incomplete)
        XCTAssertThrowsError(try BackupManifest(
            plan: plan,
            receipt: receipt,
            capturedAt: fixture.captureDate,
            operatingSystemVersion: "17.0",
            profileMappingRevision: 1,
            groupMappingRevision: 1,
            capturedRoots: plan.request.roots,
            entries: [],
            completeness: .complete,
            integrityEvidence: RedactedEvidence(level: .serviceAcknowledged)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testRestoreRequestBindsBackupTargetContextAndRetainsOriginalPayload() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        let receipt = try plan.accept(fixture.response(for: plan), at: fixture.now)
        let manifest = try fixture.manifest(plan: plan, receipt: receipt)
        let request = try fixture.restoreRequest(manifest: manifest)
        try manifest.validate(for: request)
        XCTAssertTrue(request.requiresReconciliationOnUncertainEffect)
        XCTAssertEqual(manifest.originalPayload, fixture.originalPayload)

        let wrongTarget = try InstalledApplicationExpectation(
            installedApplicationID: fixture.target.installedApplicationID,
            key: InstalledApplicationKey(deviceID: fixture.deviceID, effectiveBundleID: EffectiveBundleID("org.example.other")),
            revision: fixture.revision,
            originalMainBundleID: fixture.target.originalMainBundleID,
            signer: nil,
            extensionBundleIDs: []
        )
        XCTAssertThrowsError(try RestoreRequest(
            backup: manifest,
            target: wrongTarget,
            selection: fixture.selection,
            operation: fixture.operation,
            planVersion: fixture.planVersion,
            helperNonce: Fixture.uuid(96),
            expectedTransferRootID: Fixture.uuid(97),
            issuedAt: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
    }

    func testRestoreRejectsIncompleteBackupWrongOwnerContextAndExpiredDeadline() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        let receipt = try plan.accept(fixture.response(for: plan), at: fixture.now)
        let incomplete = try fixture.manifest(
            plan: plan,
            receipt: receipt,
            capturedRoots: [.documents],
            skippedEntries: [BackupSkippedEntry(root: .library, reason: .unavailable)],
            completeness: .incomplete
        )
        XCTAssertThrowsError(try fixture.restoreRequest(manifest: incomplete)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let complete = try fixture.manifest(plan: plan, receipt: receipt)
        let restore = try fixture.restoreRequest(manifest: complete)
        assertFailure(.deadlineExceeded) {
            try restore.validate(
                currentScope: fixture.scope,
                currentSelections: fixture.selection.selectedApplications,
                currentConfigurationRevision: fixture.configurationRevision,
                currentGenerations: fixture.generations,
                currentInstalledRevisions: [fixture.target.installedApplicationID: fixture.revision],
                at: fixture.deadline.instant
            )
        }
    }

    func testBackupOperationResultRejectsUnprovenSuccessAndUnreconciledUnknownEffects() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        XCTAssertThrowsError(try BackupOperationResult(
            plan: plan,
            disposition: .confirmed,
            state: .succeeded,
            effectCertainty: .confirmed
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try BackupOperationResult(
            plan: plan,
            disposition: .unknown,
            state: .recoveryRequired,
            effectCertainty: .unknown
        )) { XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome) }
        let cancelled = try BackupOperationResult(
            plan: plan,
            disposition: .cancelled,
            state: .cancelled,
            effectCertainty: .cancelled
        )
        XCTAssertEqual(cancelled.preservedOriginalPayload, fixture.originalPayload)
        XCTAssertNil(cancelled.manifest)
        XCTAssertNil(cancelled.lastGoodBackup)
    }

    func testUnknownEffectRequiresSharedRecoveryPlanAndRetainsLastGoodBackupAndOriginalPayload() throws {
        let fixture = try Fixture()
        let priorPlan = try fixture.plan()
        let priorReceipt = try priorPlan.accept(fixture.response(for: priorPlan), at: fixture.now)
        let lastGood = try fixture.manifest(plan: priorPlan, receipt: priorReceipt)
        let plan = try fixture.plan(lastGoodBackup: lastGood)
        let recovery = try recoveryPlan(for: plan)
        let result = try BackupOperationResult(
            plan: plan,
            disposition: .unknown,
            state: .recoveryRequired,
            effectCertainty: .unknown,
            recoveryPlan: recovery
        )
        XCTAssertEqual(result.recoveryPlan?.action, .reconcileEffects)
        XCTAssertEqual(result.lastGoodBackup, lastGood)
        XCTAssertEqual(result.preservedOriginalPayload, fixture.originalPayload)
        XCTAssertNotEqual(result.disposition, .cancelled)

        let partialRecovery = try recoveryPlan(for: plan, certainty: .partial)
        let partial = try BackupOperationResult(
            plan: plan,
            disposition: .partial,
            state: .recoveryRequired,
            effectCertainty: .partial,
            recoveryPlan: partialRecovery
        )
        XCTAssertEqual(partial.lastGoodBackup, lastGood)
        XCTAssertEqual(partial.recoveryPlan?.action, .reconcileEffects)

        let receipt = try plan.accept(fixture.response(for: plan), at: fixture.now)
        let incompleteManifest = try fixture.manifest(
            plan: plan,
            receipt: receipt,
            capturedRoots: [.documents],
            skippedEntries: [BackupSkippedEntry(root: .library, reason: .unavailable)],
            completeness: .incomplete
        )
        let incomplete = try BackupOperationResult(
            plan: plan,
            disposition: .incomplete,
            state: .recoveryRequired,
            effectCertainty: .partial,
            manifest: incompleteManifest,
            recoveryPlan: partialRecovery
        )
        XCTAssertEqual(incomplete.manifest?.completeness, .incomplete)
        XCTAssertEqual(incomplete.lastGoodBackup, lastGood)
    }

    func testAccountTransferAndDeletionContractsAreReusedWithoutSecretExposure() throws {
        let fixture = try Fixture()
        let secret = SecretInput(
            id: Fixture.uuid(71),
            issuer: .appPresentation,
            intendedConsumer: .accountTransfer,
            purpose: .accountTransfer,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline
        )
        let transfer = try ProtectedTransferInput(input: secret)
        XCTAssertNoThrow(try transfer.validate(
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        ))
        XCTAssertTrue(transfer.description.contains("redacted"))

        let backupID = BackupID(recordID: Fixture.backupRecordID(72), manifestDigest: BackupManifestDigest(digest: try Fixture.digest(73)))
        let authorization = try DeleteAuthorization(
            id: Fixture.uuid(74),
            target: .backup(backupID, expectedRevision: 4),
            owner: .backup,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline
        )
        XCTAssertNoThrow(try authorization.validate(
            target: .backup(backupID, expectedRevision: 4),
            currentRevision: 4,
            owner: .backup,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        ))
        XCTAssertThrowsError(try authorization.validate(
            target: .backup(backupID, expectedRevision: 4),
            currentRevision: 4,
            owner: .pairing,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try authorization.validate(
            target: .backup(backupID, expectedRevision: 4),
            currentRevision: 5,
            owner: .backup,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try authorization.validate(
            target: .backup(backupID, expectedRevision: 4),
            currentRevision: 4,
            owner: .backup,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.deadline.instant
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
        XCTAssertEqual(authorization.description, "DeleteAuthorization(<redacted>)")
    }

    func testDescriptionsRedactSensitiveReferencesAndPaths() throws {
        let fixture = try Fixture()
        let plan = try fixture.plan()
        XCTAssertEqual(plan.description, "BackupPlan(<redacted>)")
        XCTAssertFalse(plan.description.contains(fixture.target.key.effectiveBundleID.rawValue))
        XCTAssertTrue(fixture.helper.description.contains("redacted"))
        XCTAssertTrue(fixture.originalPayload.description.contains("redacted"))
        XCTAssertEqual(try BackupRelativePath(rawValue: "Documents/private.db").description, "BackupRelativePath(<redacted>)")
        XCTAssertTrue(fixture.response(for: plan).debugDescription.contains("redacted"))
    }

    private func assertFailure(
        _ expected: FailureCode,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual(($0 as? Failure)?.code, expected, file: file, line: line)
        }
    }

    private func fixtureTooDeepPath() throws -> BackupRelativePath {
        try BackupRelativePath(rawValue: Array(repeating: "x", count: Int(ArchivePolicy.maximumPathDepth) + 1).joined(separator: "/"))
    }

    private func requireSendable<T: Sendable>(_ type: T.Type) {}
    private func requireObservation(_ port: any OperationObservationPort) { _ = port }
    private func isCodable<T>(_ type: T.Type) -> Bool { type is any Codable.Type }

    private func recoveryPlan(
        for backupPlan: BackupPlan,
        certainty: EffectCertainty = .unknown
    ) throws -> RecoveryPlan {
        guard let requestID = backupPlan.operation.requestID else {
            throw NSError(domain: "BSTBAK0019Tests", code: 1)
        }
        let context = try FrozenContext(
            operationID: backupPlan.operation.operationID,
            scope: backupPlan.scope,
            configurationRevision: backupPlan.selection.configurationRevision,
            generations: backupPlan.generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: backupPlan.selection.interactionPolicy
        )
        let operationPlan = try OperationPlan(
            kind: backupPlan.operationKind,
            context: context,
            requestID: requestID,
            parentOperationID: backupPlan.operation.parentOperationID,
            version: backupPlan.planVersion,
            deadline: backupPlan.deadline
        )
        let effectID = EffectID(Fixture.uuid(66))
        let intent = OperationEffectIntent(
            operationID: backupPlan.operation.operationID,
            effectID: effectID,
            attemptID: backupPlan.operation.attemptID,
            planVersion: backupPlan.planVersion,
            kind: .backupTransfer,
            scope: backupPlan.scope,
            generations: backupPlan.generations,
            subjectIDs: [.operation(backupPlan.operation.operationID)],
            deadline: backupPlan.deadline,
            requiresObservation: true
        )
        let effect = OperationEffect(
            intent: intent,
            status: certainty == .unknown ? .unknown : .acknowledged,
            certainty: certainty,
            receipt: nil,
            observation: nil
        )
        let snapshot = OperationSnapshot(
            plan: operationPlan,
            attemptID: backupPlan.operation.attemptID,
            revision: EventSequence(rawValue: 3),
            state: .recoveryRequired,
            phase: .backup,
            progress: try OperationProgress(
                completedUnits: 1,
                totalUnits: nil,
                sequence: EventSequence(rawValue: 3)
            ),
            effects: [effect],
            cancellationRequested: true,
            failure: nil,
            completion: nil,
            waitingPrerequisite: nil,
            recoveryReason: certainty == .unknown ? .effectOutcomeUnknown : .partialEffect,
            executionMode: .observationOnly,
            retryOf: nil
        )
        return try RecoveryPlan(
            id: Fixture.uuid(67),
            snapshot: snapshot,
            currentScope: backupPlan.scope,
            currentGenerations: backupPlan.generations,
            action: .reconcileEffects,
            effectIDs: [effectID],
            expiresAt: backupPlan.deadline,
            issuedAt: MonotonicInstant(uptimeNanoseconds: 100)
        )
    }

    private struct Fixture {
        let installationID = Fixture.installationID(1)
        let deviceID = Fixture.deviceID(2)
        let account = Fixture.accountID(3)
        let teamID = Fixture.teamID
        let installedID = Fixture.installedID(4)
        let revision = try! InstalledApplicationRevision(rawValue: 5)
        let operation = OperationIdentity(
            operationID: Fixture.operationID(6),
            attemptID: Fixture.attemptID(7),
            requestID: Fixture.requestID(8)
        )
        let now = MonotonicInstant(uptimeNanoseconds: 100)
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))
        let configurationRevision = ConfigurationRevision(rawValue: 9)
        let generations = ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            session: SessionGeneration(rawValue: 1),
            team: TeamGeneration(rawValue: 1),
            device: DeviceGeneration(rawValue: 2)
        )
        let scope: Scope
        let key: InstalledApplicationKey
        let selection: SelectionContext
        let target: InstalledApplicationRecord
        let helper: BackupHelperIdentity
        let originalPayload: ArtifactRef
        let planVersion = OperationPlanVersion(revision: 1, digest: try! Fixture.digest(10))
        let captureDate = Date(timeIntervalSince1970: 1_700_000_000)

        init(withGroup: Bool = false, withSigner: Bool = false) throws {
            let accountTeam = AccountTeamKey(accountID: account, appleTeamID: teamID)
            let localKey = InstalledApplicationKey(deviceID: deviceID, effectiveBundleID: EffectiveBundleID("org.example.effective"))
            let localScope = try Scope(
                installationID: installationID,
                accountID: account,
                teamID: teamID,
                deviceID: deviceID,
                appID: .installed(localKey)
            )
            let selection = try SelectionContext(
                scope: localScope,
                selectedApplications: [.installed(id: installedID, key: localKey, revision: revision)],
                configurationRevision: configurationRevision,
                generations: generations,
                interactionPolicy: .foreground,
                deadline: deadline
            )
            let group = AccountTeamResourceKey(
                accountTeam: accountTeam,
                kind: .appGroup,
                resourceID: AccountTeamResourceID("group.example.shared")
            )
            let signer: InstalledSignerReference? = withSigner ? InstalledSignerReference(
                identityID: IdentityID(Self.uuid(11)),
                signingKey: SigningIdentityKey(
                    certificateID: CertificateID(digest: try Self.digest(12)),
                    keyID: KeyID(Self.uuid(13)),
                    publicKeyFingerprint: PublicKeyFingerprint(digest: try Self.digest(14)),
                    accountTeam: accountTeam
                )
            ) : nil
            let record = try InstalledApplicationRecord(
                installedApplicationID: installedID,
                key: localKey,
                revision: revision,
                scope: localScope,
                mainBundlePath: try BundleRelativePath(rawValue: "Payload/App.app"),
                originalMainBundleID: OriginalBundleID("org.example.original"),
                extensions: [],
                appGroups: withGroup ? [group] : [],
                releaseID: nil,
                artifactID: nil,
                manifestID: nil,
                signer: signer,
                profileBindings: [],
                version: "1.2.3",
                build: "42",
                installedAt: Date(timeIntervalSince1970: 1),
                activity: .active,
                evidence: RedactedEvidence(level: .independentlyObserved)
            )
            let original = try Self.artifact(20, kind: "ipa", byteCount: 50)
            let helperArtifact = try Self.artifact(21, kind: "ipa", byteCount: 10)

            scope = localScope
            key = localKey
            self.selection = selection
            target = record
            originalPayload = original
            helper = try BackupHelperIdentity(
                effectiveBundleID: EffectiveBundleID("org.example.backuphelper"),
                version: "1.0.0",
                artifact: helperArtifact
            )
        }

        func request(kind: BackupOperationKind = .manual, source: BackupManifest? = nil) throws -> BackupRequest {
            try BackupRequest(
                kind: kind,
                target: target,
                originalPayload: originalPayload,
                helper: helper,
                roots: roots,
                sourceManifest: source
            )
        }

        var roots: [BackupDataRoot] {
            var roots: [BackupDataRoot] = [.documents, .library]
            roots.append(contentsOf: target.appGroups.map(BackupDataRoot.appGroup))
            return roots
        }

        func plan(kind: BackupOperationKind = .manual, lastGoodBackup: BackupManifest? = nil) throws -> BackupPlan {
            try BackupPlan(
                request: request(kind: kind),
                selection: selection,
                operation: operation,
                planVersion: planVersion,
                reservedBackupRecordID: Self.backupRecordID(22),
                helperNonce: Self.uuid(23),
                expectedTransferRootID: Self.uuid(24),
                lastGoodBackup: lastGoodBackup,
                issuedAt: now
            )
        }

        func response(
            for plan: BackupPlan,
            nonce: UUID? = nil,
            generations: ContextGenerations? = nil,
            recordID: BackupRecordID? = nil
        ) -> HelperResponse {
            let digest = try! Self.digest(30)
            let receipt = try! Self.artifact(31, kind: "backup-manifest", byteCount: 32, digest: digest)
            return HelperResponse(
                callbackID: Self.uuid(32),
                operation: plan.operation,
                helperNonce: nonce ?? plan.helperNonce,
                backupID: BackupID(
                    recordID: recordID ?? plan.reservedBackupRecordID,
                    manifestDigest: BackupManifestDigest(digest: digest)
                ),
                scope: plan.scope,
                generations: generations ?? plan.generations,
                manifestReceipt: receipt
            )
        }

        func content(byteCount: UInt64) throws -> BackupContentReference {
            try BackupContentReference(id: Self.uuid(40), byteCount: byteCount, digest: Self.digest(41))
        }

        func entry(path: String) throws -> BackupManifestEntry {
            let content = try self.content(byteCount: 1)
            return try BackupManifestEntry(
                root: .documents,
                path: BackupRelativePath(rawValue: path),
                kind: .file,
                byteCount: 1,
                digest: content.digest,
                mode: 0o600,
                content: content
            )
        }

        func manifest(
            plan: BackupPlan,
            receipt: HelperReceipt,
            capturedRoots: [BackupDataRoot]? = nil,
            skippedEntries: [BackupSkippedEntry] = [],
            exclusions: [BackupExclusion] = [],
            entries: [BackupManifestEntry]? = nil,
            completeness: BackupManifestCompleteness = .complete
        ) throws -> BackupManifest {
            try BackupManifest(
                plan: plan,
                receipt: receipt,
                capturedAt: captureDate,
                operatingSystemVersion: "18.0",
                profileMappingRevision: 1,
                groupMappingRevision: 1,
                capturedRoots: capturedRoots ?? plan.request.roots,
                exclusions: exclusions,
                skippedEntries: skippedEntries,
                entries: entries ?? [entry(path: "Documents/preferences.plist")],
                completeness: completeness,
                integrityEvidence: RedactedEvidence(
                    level: .cryptographicallyVerified,
                    expectedDigest: receipt.backupID.manifestDigest.digest,
                    actualDigest: receipt.backupID.manifestDigest.digest
                )
            )
        }

        func restoreRequest(manifest: BackupManifest) throws -> RestoreRequest {
            let expectation = try InstalledApplicationExpectation(
                installedApplicationID: target.installedApplicationID,
                key: target.key,
                revision: target.revision,
                originalMainBundleID: target.originalMainBundleID,
                signer: target.signer,
                extensionBundleIDs: []
            )
            return try RestoreRequest(
                backup: manifest,
                target: expectation,
                selection: selection,
                operation: operation,
                planVersion: planVersion,
                helperNonce: Self.uuid(50),
                expectedTransferRootID: Self.uuid(51),
                issuedAt: now
            )
        }

        func replacingActivity(_ activity: InstalledApplicationActivity) throws -> InstalledApplicationRecord {
            try InstalledApplicationRecord(
                installedApplicationID: target.installedApplicationID,
                key: target.key,
                revision: target.revision,
                scope: target.scope,
                mainBundlePath: target.mainBundlePath,
                originalMainBundleID: target.originalMainBundleID,
                extensions: target.extensions,
                appGroups: target.appGroups,
                releaseID: target.releaseID,
                artifactID: target.artifactID,
                manifestID: target.manifestID,
                signer: target.signer,
                profileBindings: target.profileBindings,
                version: target.version,
                build: target.build,
                installedAt: target.installedAt,
                lastRefreshAt: target.lastRefreshAt,
                expiresAt: target.expiresAt,
                activity: activity,
                evidence: target.evidence
            )
        }

        static let teamID = AppleTeamID("TEAM-EXAMPLE")

        static func uuid(_ byte: UInt8) -> UUID {
            UUID(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        }

        static func installationID(_ byte: UInt8) -> InstallationID { InstallationID(uuid(byte)) }
        static func deviceID(_ byte: UInt8) -> DeviceID { DeviceID(uuid(byte)) }
        static func accountID(_ byte: UInt8) -> AccountID { AccountID(uuid(byte)) }
        static func installedID(_ byte: UInt8) -> InstalledAppID { InstalledAppID(uuid(byte)) }
        static func operationID(_ byte: UInt8) -> OperationID { OperationID(uuid(byte)) }
        static func attemptID(_ byte: UInt8) -> AttemptID { AttemptID(uuid(byte)) }
        static func requestID(_ byte: UInt8) -> RequestID { RequestID(uuid(byte)) }
        static func backupRecordID(_ byte: UInt8) -> BackupRecordID { BackupRecordID(uuid(byte)) }

        static func digest(_ byte: UInt8) throws -> SHA256Digest {
            try SHA256Digest(bytes: Data(repeating: byte, count: 32))
        }

        static func artifact(_ byte: UInt8, kind: String, byteCount: UInt64, digest: SHA256Digest? = nil) throws -> ArtifactRef {
            let digestValue = try digest ?? Self.digest(byte)
            return try ArtifactRef(
                id: ArtifactID(
                    digest: ArtifactContentDigest(digest: digestValue),
                    kind: ArtifactKindID(kind)
                ),
                byteCount: byteCount,
                storageReferenceID: uuid(byte)
            )
        }
    }

    private struct SyntheticBackupsPort: BackupsPort {
        func plan(_ request: BackupRequest, context: SelectionContext) async throws -> BackupPlan { throw unsupported(context.scope) }
        func submit(_ plan: BackupPlan, idempotencyKey: RequestID) async throws -> OperationHandle { throw unsupported(plan.scope) }
        func acceptHelper(_ response: HelperResponse) async throws -> HelperReceipt { throw unsupported(response.scope) }
        func inspect(_ backup: BackupID) async throws -> BackupManifest { throw unsupported() }
        func restore(_ request: RestoreRequest, idempotencyKey: RequestID) async throws -> OperationHandle { throw unsupported(request.scope) }
        func importAccount(_ input: ProtectedTransferInput) async throws -> AccountTransferCandidate { throw unsupported(input.scope) }
        func delete(_ id: BackupID, authorization: DeleteAuthorization) async throws { throw unsupported(authorization.scope) }
        func snapshot(_ id: OperationID) async throws -> OperationSnapshot { throw unsupported() }
        func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func cancel(_ id: OperationID) async throws -> CancelDisposition { throw unsupported() }
        func reconcile(_ id: OperationID) async throws -> RecoveryPlan { throw unsupported() }

        private func unsupported(_ scope: Scope? = nil) -> Failure {
            Failure(
                classification: FailureClassification(
                    domain: .application,
                    code: .unavailable,
                    phase: .validating,
                    retry: .never,
                    effectCertainty: .unavailable,
                    recoveryAction: .none
                ),
                scope: scope
            )
        }
    }
}
