@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTBAK0016Tests: XCTestCase {
    func testHistoricalProfileBehaviorIsUnavailableAtEveryVersion() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record()
        let selection = try f.selection(installed)
        for (major, minor, patch, sourceLegacy) in [(13, 4, 99, true), (13, 5, 0, false), (14, 8, 1, false),
                                                    (15, 0, 0, false), (27, 3, 0, false)] {
            let device = try f.device(major, minor, patch)
            for kind in [BackupOperationKind.deactivate, .activate, .restore] {
                let current = LegacyDeactivationActivation.Current(selection: selection, installed: installed, device: device)
                let owner = LegacyDeactivationActivation(readCurrent: { _ in current }, clock: f.repo.clock)
                let unavailable = try await owner.diagnose(kind, selection: selection)
                XCTAssertEqual(unavailable.requestedKind, kind)
                XCTAssertEqual(unavailable.sourceWouldSelectLegacy, sourceLegacy)
                XCTAssertEqual(unavailable.historicalBehavior, kind == .deactivate ? .removeProfilesAndMarkInactive : .refreshProfiles)
                XCTAssertNil(unavailable.backupRoute)
                XCTAssertEqual(unavailable.failure.code, .unavailable)
                XCTAssertEqual(unavailable.failure.effectCertainty, .unavailable)
                XCTAssertEqual(unavailable.failure.retry, .never)
                XCTAssertNil(unavailable.failure.operationID)
            }
        }
    }

    func testLegacyPersistedTrueRemainsAnInertMigrationInput() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record()
        let selection = try f.selection(installed)
        let device = try f.device(15)
        let migrated = try M12Settings.migrateOwnerState(
            [try M12LegacySettingEntry(key: "isLegacyDeactivationSupported", value: SettingValue(boolean: true))],
            sourceSchema: .unversionedUserDefaults, deviceScope: device.scope,
            operatingSystemVersion: device.operatingSystemVersion)
        XCTAssertEqual(migrated.deviceState, device)
        XCTAssertFalse(migrated.deviceState.isLegacyDeactivationSupported)
        let owner = LegacyDeactivationActivation(readCurrent: { _ in
            .init(selection: selection, installed: installed, device: migrated.deviceState)
        }, clock: f.repo.clock)
        let unavailable = try await owner.diagnose(.deactivate, selection: selection)
        XCTAssertFalse(unavailable.sourceWouldSelectLegacy)
        XCTAssertEqual(unavailable.failure.code, .unavailable)
        XCTAssertNil(unavailable.backupRoute)
    }

    func testSeparateRoutesRequireExactModernCandidateOnSupportedOS() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let active = try f.record()
        let inactive = try f.record(revision: 2, activity: .inactive)
        let manifest = try f.manifest(capturing: active)
        let routes: [(BackupOperationKind, InstalledApplicationRecord, BackupManifest?)] = [
            (.deactivate, active, nil), (.activate, inactive, manifest), (.restore, active, manifest)
        ]
        for (kind, installed, source) in routes {
            let selection = try f.selection(installed)
            let candidate = try f.backup(kind, installed: installed, from: source)
            try candidate.validate(selection: selection, at: f.repo.clock.now())
            for major in [13, 14, 15, 27] {
                let device = try f.device(major, 4, 0)
                let current = LegacyDeactivationActivation.Current(selection: selection, installed: installed, device: device,
                    backupCandidate: candidate)
                let owner = LegacyDeactivationActivation(readCurrent: { _ in current }, clock: f.repo.clock)
                let unavailable = try await owner.diagnose(kind, selection: selection)
                XCTAssertEqual(unavailable.backupRoute, major >= 15 ? kind : nil)
                XCTAssertEqual(unavailable.failure.code, .unavailable)
                XCTAssertNil(unavailable.failure.attemptID)
            }
        }
    }

    func testWrongBackupKindStaleCandidateAndWrongOriginalNeverOfferAnotherRoute() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record(revision: 2)
        let selection = try f.selection(installed)
        let device = try f.device(15)
        let wrongOriginal = try BackupRequest(kind: .deactivate, target: installed, originalPayload: f.helper.artifact,
            helper: f.helper, roots: [.documents, .library])
        let candidates = [try f.backup(.manual, installed: installed), try f.backup(.deactivate, installed: f.record()), wrongOriginal]
        for candidate in candidates {
            let owner = LegacyDeactivationActivation(readCurrent: { _ in
                .init(selection: selection, installed: installed, device: device, backupCandidate: candidate)
            }, clock: f.repo.clock)
            let unavailable = try await owner.diagnose(.deactivate, selection: selection)
            XCTAssertNil(unavailable.backupRoute)
            XCTAssertEqual(unavailable.failure.code, .unavailable)
        }
    }

    func testStaleScopesGenerationsAndInstalledRevisionsFailClosed() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record()
        let selection = try f.selection(installed)
        let device = try f.device(15)
        let renamedAccount = try Scope(installationID: f.repo.scope.installationID,
            accountID: .init(UUID()), teamID: f.repo.scope.teamID, deviceID: f.repo.key.deviceID, appID: .installed(f.repo.key))
        let alternate = try f.repo.record(1, scope: renamedAccount)
        let otherDevice = try M12DeviceOwnerState(scope: Scope(installationID: f.repo.scope.installationID,
            deviceID: .init(UUID())), operatingSystemVersion: device.operatingSystemVersion)
        let otherInstallation = try M12DeviceOwnerState(scope: Scope(installationID: .init(UUID()),
            deviceID: f.repo.key.deviceID), operatingSystemVersion: device.operatingSystemVersion)
        let choices: [LegacyDeactivationActivation.Current] = [
            .init(selection: selection, installed: alternate, device: device),
            .init(selection: selection, installed: installed, device: otherDevice),
            .init(selection: selection, installed: installed, device: otherInstallation),
            .init(selection: selection, installed: try f.record(revision: 2), device: device),
            .init(selection: try f.selection(installed, configurationRevision: 2), installed: installed, device: device),
            .init(selection: try f.selection(installed, generations: .init(account: .init(rawValue: 1), team: .init(rawValue: 1),
                device: .init(rawValue: 2))), installed: installed, device: device),
        ]
        for current in choices {
            let owner = LegacyDeactivationActivation(readCurrent: { _ in current }, clock: f.repo.clock)
            await expect(.staleGeneration, selection) { _ = try await owner.diagnose(.deactivate, selection: selection) }
        }
    }

    func testManualAndUninstalledSelectionsDoNotReadCurrentState() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record()
        let selection = try f.selection(installed)
        let imported = try SelectionContext(scope: selection.scope,
            selectedApplications: [.imported(artifactID: f.payload.id, manifestID: nil, originalBundleID: installed.originalMainBundleID)],
            configurationRevision: selection.configurationRevision, generations: selection.generations,
            interactionPolicy: .foreground, deadline: selection.deadline)
        let owner = LegacyDeactivationActivation(readCurrent: { _ in
            XCTFail("No owner read for a malformed legacy request")
            throw CocoaError(.fileReadUnknown)
        }, clock: f.repo.clock)
        await expect(.invalidInput, selection) { _ = try await owner.diagnose(.manual, selection: selection) }
        await expect(.invalidInput, imported) { _ = try await owner.diagnose(.deactivate, selection: imported) }
    }

    func testCancellationBeforeAndAfterOwnerReadReturnsNoDiagnosis() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record()
        let selection = try f.selection(installed)
        let device = try f.device(15)
        let noReader = LegacyDeactivationActivation(readCurrent: { _ in
            XCTFail("Cancelled request started an owner read")
            throw CocoaError(.fileReadUnknown)
        }, clock: f.repo.clock)
        let before = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await noReader.diagnose(.deactivate, selection: selection)
        }
        await expect(.cancelled, selection) { _ = try await before.value }
        let reads = LegacyReadCounter()
        let owner = LegacyDeactivationActivation(readCurrent: { _ in
            await reads.record()
            withUnsafeCurrentTask { $0?.cancel() }
            return .init(selection: selection, installed: installed, device: device)
        }, clock: f.repo.clock)
        let during = Task { try await owner.diagnose(.deactivate, selection: selection) }
        await expect(.cancelled, selection) { _ = try await during.value }
        let count = await reads.count
        XCTAssertEqual(count, 1)
    }

    func testDeadlineBeforeAndDuringReadLeavesNoRoute() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record()
        let selection = try f.selection(installed)
        let clock = LegacyDiagnosticClock()
        let device = try f.device(15)
        let reads = LegacyReadCounter()
        let owner = LegacyDeactivationActivation(readCurrent: { _ in
            await reads.record()
            clock.expire(selection.deadline)
            return .init(selection: selection, installed: installed, device: device)
        }, clock: clock)
        await expect(.deadlineExceeded, selection) { _ = try await owner.diagnose(.deactivate, selection: selection) }
        await expect(.deadlineExceeded, selection) { _ = try await owner.diagnose(.deactivate, selection: selection) }
        let count = await reads.count
        XCTAssertEqual(count, 1)
    }

    func testOwnerStorageFailureAndCompatibilityDescriptionsRedactPrivateValues() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let installed = try f.record()
        let selection = try f.selection(installed)
        let device = try f.device(15)
        let current = LegacyDeactivationActivation.Current(selection: selection, installed: installed, device: device)
        let diagnosis = try await LegacyDeactivationActivation(readCurrent: { _ in current }, clock: f.repo.clock)
            .diagnose(.deactivate, selection: selection)
        let owner = LegacyDeactivationActivation(readCurrent: { _ in
            throw NSError(domain: "private-backup-reader-sentinel", code: 6248,
                userInfo: [NSLocalizedDescriptionKey: installed.key.effectiveBundleID.rawValue])
        }, clock: f.repo.clock)
        do {
            _ = try await owner.diagnose(.deactivate, selection: selection)
            XCTFail("Expected typed storage read failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.retry, .safeRead)
            XCTAssertEqual(failure.backendCode, 6248)
            XCTAssertEqual(failure.scope, installed.scope)
            let descriptions = [String(describing: failure), String(reflecting: failure), String(describing: current),
                                String(reflecting: current), String(describing: diagnosis), String(reflecting: diagnosis)]
            for value in ["private-backup-reader-sentinel", "6248", installed.key.effectiveBundleID.rawValue,
                          installed.scope.installationID.rawValue.uuidString, installed.installedApplicationID.rawValue.uuidString] {
                XCTAssertTrue(descriptions.allSatisfy { !$0.contains(value) })
            }
        }
    }

    func testRepeatedLegacyDiagnosisLeavesInstalledProfileAndPendingJournalUntouchedAcrossReopen() async throws {
        let f = try LegacyActivationFixture()
        defer { f.cleanup() }
        let repo = f.repo
        let store = try await repo.open()
        let m11 = try repo.owner(store)
        let hold = try await repo.artifact(2, store: store)
        let installed = try repo.record(1, hold: hold, signing: 1, profileRevision: 1)
        let published = try await repo.completion(.install, owner: m11)
        let installedState = try repo.observation(published, current: installed)
        _ = try await m11.commitOutcome(published, installedState: installedState, holds: [hold], recovery: repo.eventResources)

        // This is a fixture journal claim with an unresolved effect, not a device call.
        let pending = try await repo.submitted(.profileRefresh, owner: m11)
        let before = try await store.recoveryStoreRevision(schema: repo.schema)
        let selection = try f.selection(installed)
        let device = try f.device(13, 4, 0)
        let reads = LegacyReadCounter()
        let owner = LegacyDeactivationActivation(readCurrent: { exact in
            await reads.record()
            XCTAssertEqual(exact, selection)
            let record = try await m11.record(installed.installedApplicationID, scope: exact.scope,
                generations: exact.generations, deadline: exact.deadline)
            return .init(selection: exact, installed: try XCTUnwrap(record), device: device)
        }, clock: repo.clock)

        for _ in 0..<2 {
            for kind in [BackupOperationKind.deactivate, .activate, .restore] {
                let value = try await owner.diagnose(kind, selection: selection)
                XCTAssertEqual(value.failure.code, .unavailable)
                XCTAssertNil(value.backupRoute)
            }
        }
        let count = await reads.count
        XCTAssertEqual(count, 6)
        let after = try await store.recoveryStoreRevision(schema: repo.schema)
        XCTAssertEqual(after, before)
        try await store.close()
        let reopened = try await repo.open()
        let reopenedOwner = try repo.owner(reopened)
        let saved = try await repo.read(reopenedOwner)
        XCTAssertEqual(saved, installed)
        XCTAssertEqual(saved?.profileBindings, installed.profileBindings)
        let originalAttempt = try await reopenedOwner.recoverySnapshot(pending.operationID, scope: repo.scope,
            generations: repo.generations, deadline: repo.deadline)
        XCTAssertEqual(originalAttempt, pending)
        XCTAssertTrue(originalAttempt.hasUnresolvedEffects)
        let reopenedRevision = try await reopened.recoveryStoreRevision(schema: repo.schema)
        XCTAssertEqual(reopenedRevision, before)
        let result = try await reopenedOwner.reconcileOutcome(published, installedState: installedState, deadline: repo.deadline)
        XCTAssertEqual(result?.outcome, .outcomeCommitted(published, installedState: installedState))
        try await reopened.close()
    }

    private func expect(_ code: FailureCode, _ selection: SelectionContext, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed legacy request failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.scope, selection.scope, file: file, line: line)
            XCTAssertNil(failure.operationID, file: file, line: line)
        } catch {
            XCTFail("Expected a typed legacy request failure", file: file, line: line)
        }
    }
}

private struct LegacyActivationFixture: Sendable {
    let repo: InstalledRepositoryFixture
    let payload: ArtifactRef
    let helper: BackupHelperIdentity

    init() throws {
        let repo = try InstalledRepositoryFixture()
        self.repo = repo
        payload = try ArtifactRef(id: .init(digest: .init(digest: repo.digest(5)), kind: .init("ipa")),
            byteCount: 15, manifestID: .init(digest: repo.digest(4)), storageReferenceID: UUID())
        let helperPayload = try ArtifactRef(id: .init(digest: .init(digest: repo.digest(6)), kind: .init("ipa")),
            byteCount: 30, storageReferenceID: UUID())
        helper = try BackupHelperIdentity(effectiveBundleID: .init(rawValue: "example.private.helper"),
            version: "1.0", artifact: helperPayload)
    }

    func cleanup() { repo.persistence.cleanup() }

    func record(revision: UInt64 = 1, activity: InstalledApplicationActivity = .active) throws -> InstalledApplicationRecord {
        try InstalledApplicationRecord(installedApplicationID: repo.installedID, key: repo.key,
            revision: .init(rawValue: revision), scope: repo.scope, mainBundlePath: .init(rawValue: "Payload/Private.app"),
            originalMainBundleID: .init(rawValue: "example.private.original"), extensions: [], artifactID: payload.id,
            manifestID: payload.manifestID, profileBindings: [], version: "1", installedAt: repo.date, activity: activity,
            evidence: .init(level: .independentlyObserved))
    }

    func selection(_ installed: InstalledApplicationRecord, configurationRevision: UInt64 = 1,
                   generations: ContextGenerations? = nil) throws -> SelectionContext {
        try SelectionContext(scope: installed.scope, selectedApplications: [.installed(id: installed.installedApplicationID,
            key: installed.key, revision: installed.revision)], configurationRevision: .init(rawValue: configurationRevision),
            generations: generations ?? repo.generations, interactionPolicy: .foreground, deadline: repo.deadline)
    }

    func device(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) throws -> M12DeviceOwnerState {
        try M12DeviceOwnerState(scope: Scope(installationID: repo.scope.installationID, deviceID: repo.key.deviceID),
            operatingSystemVersion: .init(major: major, minor: minor, patch: patch))
    }

    func backup(_ kind: BackupOperationKind, installed: InstalledApplicationRecord,
                from source: BackupManifest? = nil) throws -> BackupRequest {
        try BackupRequest(kind: kind, target: installed, originalPayload: payload, helper: helper,
            roots: [.documents, .library], sourceManifest: source)
    }

    func manifest(capturing installed: InstalledApplicationRecord) throws -> BackupManifest {
        let operation = repo.persistence.newOperation()
        let digest = try repo.digest(7)
        let plan = try BackupPlan(request: backup(.manual, installed: installed), selection: selection(installed),
            operation: operation, planVersion: .init(revision: 1, digest: digest), reservedBackupRecordID: .init(UUID()),
            helperNonce: UUID(), expectedTransferRootID: UUID(), issuedAt: repo.clock.now())
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("backup-manifest")),
            byteCount: 30, storageReferenceID: UUID())
        let response = HelperResponse(callbackID: UUID(), operation: operation, helperNonce: plan.helperNonce,
            backupID: .init(recordID: plan.reservedBackupRecordID, manifestDigest: .init(digest: digest)),
            scope: installed.scope, generations: repo.generations, manifestReceipt: artifact)
        return try BackupManifest(plan: plan, receipt: HelperReceipt(response: response, acceptedAt: repo.clock.now()),
            capturedAt: repo.date, operatingSystemVersion: "15.0", profileMappingRevision: 1, groupMappingRevision: 1,
            capturedRoots: [.documents, .library], entries: [], completeness: .complete,
            integrityEvidence: .init(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest))
    }
}

private actor LegacyReadCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

private final class LegacyDiagnosticClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func expire(_ deadline: MonotonicDeadline) { lock.withLock { instant = deadline.instant } }
}
