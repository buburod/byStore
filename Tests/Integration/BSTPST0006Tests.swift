@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import CoreData
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Security
import SQLite3
import XCTest

final class BSTPST0006Tests: XCTestCase {
    func testSameProcessAuthorityLeasesShareLockUntilLastRelease() throws {
        let fixture = try StoreFixture()
        try FileManager.default.createDirectory(
            at: fixture.rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let first = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let second = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        XCTAssertTrue(first.isHeld)
        XCTAssertTrue(second.isHeld)
        first.close()
        XCTAssertFalse(first.isHeld)
        XCTAssertTrue(second.isHeld)
        second.close()
        XCTAssertFalse(second.isHeld)
    }

#if os(macOS)
    func testOpenStoreHoldsMigrationAuthorityAcrossProcessBoundaryUntilClosed() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        let secondStore = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            return XCTFail("The fixture store should open before probing its cross-process lock.")
        }
        guard case .ready = try await secondStore.open(fixture.schema) else {
            return XCTFail("A same-process store actor should share the serialized writer authority.")
        }

        let whileOpen = try runExternalLockProbe(in: fixture.rootURL)
        XCTAssertEqual(whileOpen.status, 73)
        XCTAssertEqual(whileOpen.output.trimmingCharacters(in: .whitespacesAndNewlines), "blocked")

        try await store.close()
        let whileSecondActorOpen = try runExternalLockProbe(in: fixture.rootURL)
        XCTAssertEqual(whileSecondActorOpen.status, 73)
        XCTAssertEqual(whileSecondActorOpen.output.trimmingCharacters(in: .whitespacesAndNewlines), "blocked")

        try await secondStore.close()
        let afterClose = try runExternalLockProbe(in: fixture.rootURL)
        XCTAssertEqual(afterClose.status, 0)
        XCTAssertEqual(afterClose.output.trimmingCharacters(in: .whitespacesAndNewlines), "acquired")
    }

    func testIndependentProcessesCannotBothAcquireMigrationAuthority() throws {
        let fixture = try StoreFixture()
        try FileManager.default.createDirectory(
            at: fixture.rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let holder = try startExternalLockHolder(in: fixture.rootURL)
        defer {
            if holder.process.isRunning {
                try? holder.input.fileHandleForWriting.write(contentsOf: Data("release\n".utf8))
                try? holder.input.fileHandleForWriting.close()
                holder.process.waitUntilExit()
            }
        }
        let holderLine = holder.output.fileHandleForReading.availableData
        XCTAssertTrue(String(decoding: holderLine, as: UTF8.self).contains("acquired"))

        let concurrentContender = try runExternalLockProbe(in: fixture.rootURL)
        XCTAssertEqual(concurrentContender.status, 73)
        XCTAssertEqual(concurrentContender.output.trimmingCharacters(in: .whitespacesAndNewlines), "blocked")

        try holder.input.fileHandleForWriting.write(contentsOf: Data("release\n".utf8))
        try holder.input.fileHandleForWriting.close()
        holder.process.waitUntilExit()
        XCTAssertEqual(holder.process.terminationStatus, 0)

        let afterOwnerExit = try runExternalLockProbe(in: fixture.rootURL)
        XCTAssertEqual(afterOwnerExit.status, 0)
        XCTAssertEqual(afterOwnerExit.output.trimmingCharacters(in: .whitespacesAndNewlines), "acquired")
    }

    func testOperatingSystemReleasesAuthorityAfterUnexpectedProcessTermination() throws {
        let fixture = try StoreFixture()
        try FileManager.default.createDirectory(
            at: fixture.rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let holder = try startExternalLockHolder(in: fixture.rootURL)
        let holderLine = holder.output.fileHandleForReading.availableData
        XCTAssertTrue(String(decoding: holderLine, as: UTF8.self).contains("acquired"))

        XCTAssertEqual(Darwin.kill(holder.process.processIdentifier, SIGKILL), 0)
        holder.process.waitUntilExit()
        XCTAssertEqual(holder.process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(holder.process.terminationStatus, SIGKILL)

        let afterCrash = try runExternalLockProbe(in: fixture.rootURL)
        XCTAssertEqual(afterCrash.status, 0)
        XCTAssertEqual(afterCrash.output.trimmingCharacters(in: .whitespacesAndNewlines), "acquired")
    }

    func testFailedStoreOpenReleasesMigrationAuthorityForAnotherProcess() async throws {
        let fixture = try StoreFixture()
        try FileManager.default.createDirectory(
            at: fixture.rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data("not-a-sqlite-store".utf8).write(to: fixture.storeURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.storeURL.path)

        let store = fixture.makeStore()
        let readiness = try await store.open(fixture.schema)
        guard case .corrupt = readiness else {
            return XCTFail("A malformed existing store should fail closed.")
        }

        let afterFailure = try runExternalLockProbe(in: fixture.rootURL)
        XCTAssertEqual(afterFailure.status, 0)
        XCTAssertEqual(afterFailure.output.trimmingCharacters(in: .whitespacesAndNewlines), "acquired")
    }

    func testPinnedV1WriterRejectsPromotedIncompatibleFixtureInSeparateProcess() async throws {
        let probePath = try XCTUnwrap(
            ProcessInfo.processInfo.environment["BYSTORE_PST0006_LEGACY_WRITER"],
            "Run scripts/test_pst0006_host.py to build the pinned older writer fixture."
        )
        let probe = URL(fileURLWithPath: probePath)
        let fixture = try StoreFixture()
        XCTAssertEqual(try runLegacyWriter(probe, fixture: fixture, mode: "seed"), "StoreReadiness(ready)")
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let candidateBytes = try Data(contentsOf: prepared.candidateURL)
        let snapshotBytes = try Data(contentsOf: prepared.snapshot.fileURL)

        // The old program is run only once the synthetic migration fixture is quiescent.
        XCTAssertEqual(try runLegacyWriter(probe, fixture: fixture, mode: "open"), "StoreReadiness(ready)")
        let result = try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority
        )
        XCTAssertEqual(result, .promoted(attemptID: prepared.snapshot.attemptID))
        prepared.authority.close()

        let promotedBytes = try Data(contentsOf: fixture.storeURL)
        XCTAssertEqual(try runLegacyWriter(probe, fixture: fixture, mode: "open"), "StoreReadiness(corrupt)")
        XCTAssertEqual(try Data(contentsOf: fixture.storeURL), promotedBytes)
        XCTAssertEqual(try Data(contentsOf: prepared.candidateURL), candidateBytes)
        XCTAssertEqual(try Data(contentsOf: prepared.snapshot.fileURL), snapshotBytes)
        let currentWriter = fixture.makeStore()
        let denied = try await currentWriter.open(fixture.schema)
        XCTAssertEqual(denied, .unsupportedSchema(actualVersion: fixture.schema.version))
        XCTAssertEqual(try Data(contentsOf: fixture.storeURL), promotedBytes)
    }

    func testPinnedPreMigrationWriterRejectsRecoveryV2Marker() async throws {
        let executable = try XCTUnwrap(
            ProcessInfo.processInfo.environment["BYSTORE_PST0006_LEGACY_WRITER"],
            "Use the host runner to build the pinned V1 writer."
        )
        let fixture = try StoreFixture()
        let probe = URL(fileURLWithPath: executable)
        XCTAssertEqual(try runLegacyWriter(probe, fixture: fixture, mode: "seed"), "StoreReadiness(ready)")
        let current = fixture.makeStore()
        let recoverySchema = try StoreSchema(id: fixture.schema.id, version: 2, minimumReadableVersion: 1)
        guard case .ready = try await current.open(recoverySchema) else { return XCTFail("V2 marker transition failed") }
        try await current.close()

        // This pinned writer predates flock participation. Exercise the marker itself
        // against the quiescent store, with no current process holding the startup lock.
        let marked = try Data(contentsOf: fixture.storeURL)
        XCTAssertEqual(try runLegacyWriter(probe, fixture: fixture, mode: "open"), "StoreReadiness(unsupportedSchema)")
        XCTAssertEqual(try Data(contentsOf: fixture.storeURL), marked)
        let restart = fixture.makeStore()
        guard case .ready = try await restart.open(recoverySchema) else { return XCTFail("V2 restart failed") }
        try await restart.close()
    }
#endif

    func testCurrentV1StartupIsRecognizedAndIdempotent() async throws {
        let fixture = try StoreFixture()
        let first = fixture.makeStore()
        guard case .ready(let firstRevision) = try await first.open(fixture.schema) else {
            return XCTFail("A new independent V1 store should initialize.")
        }
        let repeated = try await first.open(fixture.schema)
        XCTAssertEqual(repeated, .ready(firstRevision))
        try await first.close()

        let reopened = fixture.makeStore()
        let reopenedReadiness = try await reopened.open(fixture.schema)
        XCTAssertEqual(reopenedReadiness, .ready(firstRevision))
        try await reopened.close()
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName).path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
                .appendingPathComponent(StoreMigrator.stateFileName).path
        ))
    }

    func testUnknownSchemaIdentityAndUnregisteredRouteFailClosed() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let unchangedRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        try await store.close()

        let differentID = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID()),
            version: 1,
            minimumReadableVersion: 1
        )
        let wrongIdentityReadiness = try await fixture.makeStore().open(differentID)
        XCTAssertEqual(wrongIdentityReadiness, .unsupportedSchema(actualVersion: 1))

        XCTAssertFalse(StoreMigrator.routeExists(from: 1, to: 2))
        XCTAssertNil(try StoreMigrationRouteRegistry().route(from: 1, to: 2))
        XCTAssertEqual(unchangedRevision.value, 0)
    }

    func testUnregisteredVersionCannotInitializePrivateStore() async throws {
        let fixture = try StoreFixture()
        let unsupportedVersion = PrivateStore.configurationWriterSchemaVersion + 1
        let unsupported = try StoreSchema(
            id: fixture.schema.id,
            version: unsupportedVersion,
            minimumReadableVersion: 1
        )
        let store = fixture.makeStore()
        let denied = try await store.open(unsupported)
        XCTAssertEqual(denied, .unsupportedSchema(actualVersion: unsupportedVersion))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storeURL.path))
        let recovered = try await store.open(fixture.schema)
        XCTAssertEqual(recovered.revision?.schemaVersion, 1)
        try await store.close()
    }

    func testUnsupportedStoredVersionWithV1ModelIsNeverWritable() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        try await store.close()
        try withWritableMigrationMetadata(at: fixture.storeURL, model: PrivateStore.makeModel()) { row in
            row.setValue(Int64(PrivateStore.configurationWriterSchemaVersion + 1), forKey: "schemaVersion")
        }
        let currentWriter = try StoreSchema(
            id: fixture.schema.id,
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let denied = try await store.open(currentWriter)
        XCTAssertEqual(
            denied,
            .unsupportedSchema(actualVersion: PrivateStore.configurationWriterSchemaVersion + 1)
        )
        let metadata = try readMigrationMetadata(at: fixture.storeURL, model: PrivateStore.makeModel())
        XCTAssertEqual(metadata.schemaVersion, PrivateStore.configurationWriterSchemaVersion + 1)
        XCTAssertEqual(metadata.revisionValue, "0")
    }

    func testUnregisteredMigrationRouteReturnsTypedUnsupportedRoute() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        let readiness = try await store.open(fixture.schema)
        guard case .ready = readiness else { return XCTFail("Fixture V1 store must be ready.") }
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        try await store.close()
        let migrationDirectory = fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let snapshot = try StoreMigrator.createProtectedSnapshot(
            of: fixture.storeURL,
            under: migrationDirectory,
            installationID: fixture.installationID,
            schema: fixture.schema,
            model: PrivateStore.makeModel(),
            authority: authority,
            destinationVersion: 2
        )
        XCTAssertThrowsError(try StoreMigrator.createValidatedCandidate(
            from: snapshot,
            to: 2,
            registry: StoreMigrationRouteRegistry(),
            migrationDirectoryURL: migrationDirectory,
            installationID: fixture.installationID,
            schemaID: fixture.schema.id,
            authority: authority
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .unsupportedRoute(source: 1, destination: 2))
        }
        authority.close()
        let afterStore = fixture.makeStore()
        let after = try await afterStore.open(fixture.schema)
        XCTAssertEqual(after, .ready(initialRevision))
        try await afterStore.close()
    }

    func testSyntheticRegisteredRoutePromotesAndPreservesOwnerRecords() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let sourceRows = try readMigrationOwnerRows(
            at: prepared.snapshot.fileURL,
            model: prepared.step.sourceModel
        )
        XCTAssertGreaterThanOrEqual(sourceRows.count, 4, "The synthetic store includes owner, journal, event and cursor records.")
        // Equality compares each row's stable key, owner/type, scope, generations, operation
        // identity, revision, codec version and exact payload bytes through candidate promotion.
        XCTAssertEqual(
            try readMigrationOwnerRows(at: prepared.candidateURL, model: prepared.step.destinationModel),
            sourceRows
        )

        let result = try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority
        )
        XCTAssertEqual(result, .promoted(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.destinationModel),
            sourceRows
        )
        XCTAssertEqual(
            try readMigrationMetadata(at: fixture.storeURL, model: prepared.step.destinationModel).schemaVersion,
            prepared.destinationSchema.version
        )
        XCTAssertEqual(
            try readMigrationMetadata(at: fixture.storeURL, model: prepared.step.destinationModel).revisionValue,
            try readMigrationMetadata(at: prepared.snapshot.fileURL, model: prepared.step.sourceModel).revisionValue
        )
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .completed
        )
        prepared.authority.close()
    }

    func testSnapshotAndCandidateFaultsPreserveAuthoritativeV1() async throws {
        let points: [StoreMigrationFaultPoint] = [
            .snapshotCreation,
            .snapshotValidation,
            .candidatePreparation,
            .candidateValidation
        ]

        for point in points {
            let fixture = try StoreFixture()
            do {
                _ = try await prepareSyntheticMigration(
                    in: fixture,
                    snapshotFaults: StoreMigrationFaultPlan(point: point),
                    candidateFaults: StoreMigrationFaultPlan(point: point)
                )
                XCTFail("Expected injected migration failure at \(point.rawValue).")
            } catch let error as StoreMigrationError {
                XCTAssertEqual(error, .injectedFailure(point))
            }

            let reopened = fixture.makeStore()
            guard case .ready(let revision) = try await reopened.open(fixture.schema) else {
                return XCTFail("Fault at \(point.rawValue) must preserve the source store.")
            }
            XCTAssertEqual(revision.value, 4)
            let authoritativeRows = try readMigrationOwnerRows(at: fixture.storeURL, model: PrivateStore.makeModel())
            XCTAssertGreaterThanOrEqual(authoritativeRows.count, 2)
            try await reopened.close()
            if point == .candidateValidation {
                let migrationDirectory = fixture.rootURL.appendingPathComponent(
                    StoreMigrator.snapshotDirectoryName,
                    isDirectory: true
                )
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: migrationDirectory.path)
                    .contains(where: { $0.hasPrefix("candidate-") }))
            }
        }
    }

    func testPromotionFailureBeforeReplacementAndRepeatedRecoveryPreserveSource() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        XCTAssertThrowsError(try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority,
            faults: StoreMigrationFaultPlan(point: .beforePromotion)
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .injectedFailure(.beforePromotion))
        }
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .promotionPending)
        XCTAssertThrowsError(try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority,
            faults: StoreMigrationFaultPlan(point: .promotionCallFailure)
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .snapshotFailure)
        }
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .promotionFailed)
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.sourceModel),
            try readMigrationOwnerRows(at: prepared.snapshot.fileURL, model: prepared.step.sourceModel)
        )
        prepared.authority.close()

        let recoveryAuthority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let first = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: fixture.schema,
            installationID: fixture.installationID,
            model: prepared.step.sourceModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        let second = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: fixture.schema,
            installationID: fixture.installationID,
            model: prepared.step.sourceModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(first, .recoveredNoOp(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(second, .recoveredNoOp(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.sourceModel),
            try readMigrationOwnerRows(at: prepared.snapshot.fileURL, model: prepared.step.sourceModel)
        )
        recoveryAuthority.close()
    }

    func testTamperedCandidateIsRejectedWithoutChangingLastGoodStore() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        try writeMigrationMarker(
            at: prepared.candidateURL,
            model: prepared.step.destinationModel,
            value: "tampered-candidate"
        )

        XCTAssertThrowsError(try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .invalidMigrationEvidence)
        }
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .candidateValidated)
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.sourceModel),
            try readMigrationOwnerRows(at: prepared.snapshot.fileURL, model: prepared.step.sourceModel)
        )
        prepared.authority.close()

        let reopened = fixture.makeStore()
        guard case .ready(let revision) = try await reopened.open(fixture.schema) else {
            return XCTFail("A tampered candidate must leave the last-good V1 store available.")
        }
        XCTAssertEqual(revision.value, 4)
        try await reopened.close()
    }

    func testCandidateRetryRebuildsChangedBytesAndPreservesCompletedEvidence() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let candidate = prepared.candidateURL
        let destinationModel = prepared.step.destinationModel
        let initial = try readMigrationMetadata(at: candidate, model: destinationModel)
        try withWritableMigrationMetadata(at: candidate, model: destinationModel) { row in
            row.setValue("9001", forKey: "revisionValue")
        }
        let source = try Data(contentsOf: fixture.storeURL)
        let rebuilt = try StoreMigrator.createValidatedCandidate(
            from: prepared.snapshot,
            to: prepared.destinationSchema.version,
            registry: prepared.registry,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            installationID: fixture.installationID,
            schemaID: fixture.schema.id,
            authority: prepared.authority
        )
        XCTAssertEqual(rebuilt, candidate)
        XCTAssertEqual(try readMigrationMetadata(at: rebuilt, model: destinationModel).revisionValue, initial.revisionValue)
        XCTAssertEqual(try Data(contentsOf: fixture.storeURL), source)
        XCTAssertEqual(try StoreMigrator.promoteValidatedCandidate(
            rebuilt,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority
        ), .promoted(attemptID: prepared.snapshot.attemptID))
        let completedCandidate = try Data(contentsOf: rebuilt)
        XCTAssertThrowsError(try StoreMigrator.createValidatedCandidate(
            from: prepared.snapshot,
            to: prepared.destinationSchema.version,
            registry: prepared.registry,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            installationID: fixture.installationID,
            schemaID: fixture.schema.id,
            authority: prepared.authority
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .invalidMigrationEvidence)
        }
        XCTAssertEqual(try Data(contentsOf: rebuilt), completedCandidate)
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .completed)
    }

    func testInterruptedPromotionReconcilesWithoutRollingBackCommittedCandidate() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        XCTAssertThrowsError(try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority,
            faults: StoreMigrationFaultPlan(point: .afterPromotion)
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .injectedFailure(.afterPromotion))
        }
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .promotionPending
        )
        let committedRows = try readMigrationOwnerRows(
            at: fixture.storeURL,
            model: prepared.step.destinationModel
        )
        XCTAssertEqual(
            committedRows,
            try readMigrationOwnerRows(at: prepared.snapshot.fileURL, model: prepared.step.sourceModel)
        )
        XCTAssertEqual(
            try readMigrationMetadata(at: fixture.storeURL, model: prepared.step.destinationModel).schemaVersion,
            prepared.destinationSchema.version
        )
        prepared.authority.close()

        let recoveryAuthority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let recovered = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: prepared.destinationSchema,
            installationID: fixture.installationID,
            model: prepared.step.destinationModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(recovered, .alreadyCompleted(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .completed
        )
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.destinationModel),
            committedRows
        )
        let repeated = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: prepared.destinationSchema,
            installationID: fixture.installationID,
            model: prepared.step.destinationModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(repeated, .alreadyCompleted(attemptID: prepared.snapshot.attemptID))
        recoveryAuthority.close()
    }

    func testFailureBeforeCompletionEvidenceReconcilesPromotedCandidate() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let result = try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority,
            faults: StoreMigrationFaultPlan(point: .beforeCompletionEvidence)
        )
        XCTAssertEqual(result, .promotedAwaitingEvidence(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .promotionPending)
        prepared.authority.close()

        let recoveryAuthority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let recovered = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: prepared.destinationSchema,
            installationID: fixture.installationID,
            model: prepared.step.destinationModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(recovered, .alreadyCompleted(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .completed)
        recoveryAuthority.close()
    }

    func testCompletionEvidenceFailureDoesNotRollbackAndCanBeReconciled() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let result = try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority,
            faults: StoreMigrationFaultPlan(point: .duringCompletionEvidence)
        )
        XCTAssertEqual(result, .promotedAwaitingEvidence(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .promotionCompleted
        )
        let committedRows = try readMigrationOwnerRows(
            at: fixture.storeURL,
            model: prepared.step.destinationModel
        )
        XCTAssertEqual(
            committedRows,
            try readMigrationOwnerRows(at: prepared.snapshot.fileURL, model: prepared.step.sourceModel)
        )
        prepared.authority.close()

        let recoveryAuthority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let recovered = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: prepared.destinationSchema,
            installationID: fixture.installationID,
            model: prepared.step.destinationModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(recovered, .alreadyCompleted(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.destinationModel),
            committedRows
        )
        recoveryAuthority.close()
    }

    func testInterruptedAuthorizedRollbackResumesOnlyForRecordedCandidateRevision() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let modelBox = MigrationModelBox(prepared.step.destinationModel)
        let corruptPromotedStore: @Sendable (URL) throws -> Void = { url in
            try writeMigrationMarker(at: url, model: modelBox.model, value: "synthetic-corruption")
        }

        XCTAssertThrowsError(try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority,
            faults: StoreMigrationFaultPlan(
                point: .duringRollback,
                afterReplacement: corruptPromotedStore
            )
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .recoveryRequired)
        }
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .rollbackOutcomeUnknown
        )
        XCTAssertEqual(
            try readMigrationMetadata(at: fixture.storeURL, model: prepared.step.destinationModel).migrationMarker,
            "synthetic-corruption"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.snapshot.fileURL.path))
        prepared.authority.close()

        let recoveryAuthority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let recovered = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: prepared.destinationSchema,
            installationID: fixture.installationID,
            model: prepared.step.destinationModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(recovered, .recoveredNoOp(attemptID: prepared.snapshot.attemptID))
        XCTAssertNil(try readMigrationMetadata(at: fixture.storeURL, model: prepared.step.sourceModel).migrationMarker)
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.sourceModel),
            try readMigrationOwnerRows(at: prepared.snapshot.fileURL, model: prepared.step.sourceModel)
        )
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .recoveryCompleted)
        recoveryAuthority.close()
    }

    func testRestartFinalizesDurableRollbackCompletedPhase() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let modelBox = MigrationModelBox(prepared.step.destinationModel)
        let corruptPromotedStore: @Sendable (URL) throws -> Void = { url in
            try writeMigrationMarker(at: url, model: modelBox.model, value: "synthetic-corruption")
        }

        XCTAssertThrowsError(try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority,
            faults: StoreMigrationFaultPlan(
                point: .afterRollbackCompletion,
                afterReplacement: corruptPromotedStore
            )
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .recoveryRequired)
        }
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .rollbackCompleted
        )
        XCTAssertNil(try readMigrationMetadata(at: fixture.storeURL, model: prepared.step.sourceModel).migrationMarker)
        prepared.authority.close()

        let recoveryAuthority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let recovered = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: prepared.destinationSchema,
            installationID: fixture.installationID,
            model: prepared.step.destinationModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(recovered, .recoveredNoOp(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .recoveryCompleted
        )
        let repeated = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            schema: prepared.destinationSchema,
            installationID: fixture.installationID,
            model: prepared.step.destinationModel,
            authority: recoveryAuthority,
            registry: prepared.registry
        )
        XCTAssertEqual(repeated, .recoveredNoOp(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase,
            .recoveryCompleted
        )
        recoveryAuthority.close()
    }

    func testCompletedV1AttemptDoesNotBlockInspectionForANewerSchema() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        try await store.close()
        let migrationDirectory = fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let snapshot = try StoreMigrator.createProtectedSnapshot(
            of: fixture.storeURL,
            under: migrationDirectory,
            installationID: fixture.installationID,
            schema: fixture.schema,
            model: PrivateStore.makeModel(),
            authority: authority
        )
        let attempt = try XCTUnwrap(StoreMigrator.readAttempt(under: migrationDirectory))
        _ = try StoreMigrator.record(attempt, phase: .completed, under: migrationDirectory, authority: authority)
        let newerSchema = try StoreSchema(id: fixture.schema.id, version: 2, minimumReadableVersion: 1)
        let recovery = try StoreMigrator.recoverInterruptedAttempt(
            storeURL: fixture.storeURL,
            migrationDirectoryURL: migrationDirectory,
            schema: newerSchema,
            installationID: fixture.installationID,
            model: PrivateStore.makeModel(),
            authority: authority
        )
        XCTAssertEqual(recovery, .alreadyCompleted(attemptID: snapshot.attemptID))
        authority.close()
    }

    func testSyntheticSemanticRoutePromotesAndPreservesGenericRecords() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture, kind: .semantic)
        guard case .semantic = prepared.step.kind else {
            return XCTFail("The registered test route must be classified as semantic.")
        }
        let sourceRows = try readMigrationOwnerRows(
            at: prepared.snapshot.fileURL,
            model: prepared.step.sourceModel
        )
        XCTAssertEqual(
            try readMigrationOwnerRows(at: prepared.candidateURL, model: prepared.step.destinationModel),
            sourceRows
        )
        XCTAssertEqual(
            try readMigrationMetadata(at: prepared.candidateURL, model: prepared.step.destinationModel).migrationMarker,
            "synthetic-bst-pst-0006-semantic"
        )

        let result = try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: fixture.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority
        )
        XCTAssertEqual(result, .promoted(attemptID: prepared.snapshot.attemptID))
        XCTAssertEqual(
            try readMigrationOwnerRows(at: fixture.storeURL, model: prepared.step.destinationModel),
            sourceRows
        )
    }

    func testJournalAndOutboxAreBlockedForMigrationRequiredStore() async throws {
        let fixture = try StoreFixture()
        let currentStore = fixture.makeStore()
        _ = try await currentStore.open(fixture.schema)
        let newerSchema = try StoreSchema(id: fixture.schema.id, version: 2, minimumReadableVersion: 1)
        let journal = OperationJournalStore(store: currentStore, schema: newerSchema)
        let command = JournalCommand.read(
            fixture.operation.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            after: EventSequence(rawValue: 0)
        )
        do {
            _ = try await journal.journal(command, owner: .backups)
            XCTFail("Journal access must not proceed against a migration-required schema.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        let outbox = CommittedEventOutbox(journal: journal)
        let replay = CommittedEventReplayRequest(
            operationID: fixture.operation.operationID,
            owner: .backups,
            scope: fixture.scope,
            generations: fixture.generations,
            after: EventSequence(rawValue: 0)
        )
        do {
            _ = try await outbox.replay(replay)
            XCTFail("Outbox access must not proceed against a migration-required schema.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let currentRevision = try await currentStore.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(currentRevision.value, 0)
    }

    func testMigrationAndLocalWriterAdmissionExcludeEachOther() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        // Closing an unopened actor must never release an unrelated actor's coordinator.
        try await fixture.makeStore().close()
        let coordinators = StoreMigrationCoordinatorRegistry.shared
        XCTAssertThrowsError(try coordinators.beginExclusiveMigration(for: fixture.storeURL)) {
            XCTAssertEqual($0 as? StoreMigrationError, .activeStoreCoordinator)
        }
        try await store.close()
        try coordinators.beginExclusiveMigration(for: fixture.storeURL)
        do {
            defer { coordinators.endExclusiveMigration(for: fixture.storeURL) }
            let blocked = try await store.open(fixture.schema)
            guard case .unavailable = blocked else {
                return XCTFail("A migration must fence coordinator startup before writable attachment.")
            }
        }
        let recovered = try await store.open(fixture.schema)
        XCTAssertEqual(recovered.revision?.schemaVersion, 1)
        try await store.close()
    }

    func testAnotherRootCannotUseMigrationAuthorityToReplaceStore() async throws {
        let fixture = try StoreFixture()
        let prepared = try await prepareSyntheticMigration(in: fixture)
        let other = try StoreFixture()
        try FileManager.default.createDirectory(
            at: other.rootURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.copyItem(at: fixture.storeURL, to: other.storeURL)
        let original = try Data(contentsOf: other.storeURL)
        let candidate = try Data(contentsOf: prepared.candidateURL)
        XCTAssertThrowsError(try StoreMigrator.promoteValidatedCandidate(
            prepared.candidateURL,
            to: other.storeURL,
            snapshot: prepared.snapshot,
            sourceSchema: fixture.schema,
            destinationSchema: prepared.destinationSchema,
            installationID: fixture.installationID,
            sourceModel: prepared.step.sourceModel,
            destinationModel: prepared.step.destinationModel,
            migrationDirectoryURL: prepared.migrationDirectoryURL,
            authority: prepared.authority
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .lockUnavailable)
        }
        XCTAssertEqual(try Data(contentsOf: other.storeURL), original)
        XCTAssertEqual(try Data(contentsOf: prepared.candidateURL), candidate)
        XCTAssertEqual(try StoreMigrator.readAttempt(under: prepared.migrationDirectoryURL)?.phase, .candidateValidated)
    }

    func testCompletedSnapshotCleanupPreservesLastGoodAuthoritativeStore() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let before = try await store.revision(for: fixture.scope, generations: fixture.generations)
        try await store.close()
        let migrationDirectory = fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let snapshot = try StoreMigrator.createProtectedSnapshot(
            of: fixture.storeURL,
            under: migrationDirectory,
            installationID: fixture.installationID,
            schema: fixture.schema,
            model: PrivateStore.makeModel(),
            authority: authority
        )
        let attempt = try XCTUnwrap(StoreMigrator.readAttempt(under: migrationDirectory))
        _ = try StoreMigrator.record(attempt, phase: .completed, under: migrationDirectory, authority: authority)

        XCTAssertThrowsError(try StoreMigrator.cleanupCompletedSnapshot(
            attemptID: snapshot.attemptID,
            storeURL: fixture.storeURL,
            sourceSchema: fixture.schema,
            destinationSchema: fixture.schema,
            installationID: fixture.installationID,
            sourceModel: PrivateStore.makeModel(),
            destinationModel: PrivateStore.makeModel(),
            migrationDirectoryURL: migrationDirectory,
            authority: authority,
            faults: StoreMigrationFaultPlan(point: .recoveryCleanup)
        )) { error in
            XCTAssertEqual(error as? StoreMigrationError, .injectedFailure(.recoveryCleanup))
        }
        XCTAssertEqual(try StoreMigrator.readAttempt(under: migrationDirectory)?.phase, .cleanupPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.fileURL.path))

        let cleanup = try StoreMigrator.cleanupCompletedSnapshot(
            attemptID: snapshot.attemptID,
            storeURL: fixture.storeURL,
            sourceSchema: fixture.schema,
            destinationSchema: fixture.schema,
            installationID: fixture.installationID,
            sourceModel: PrivateStore.makeModel(),
            destinationModel: PrivateStore.makeModel(),
            migrationDirectoryURL: migrationDirectory,
            authority: authority
        )
        XCTAssertEqual(cleanup, .removedSnapshot(attemptID: snapshot.attemptID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.fileURL.path))
        authority.close()
        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let after = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(after, before)
        try await reopened.close()
    }

    func testConcurrentV1StartupIsSerializedAcrossStoreInstances() async throws {
        let fixture = try StoreFixture()
        let first = fixture.makeStore()
        let second = fixture.makeStore()
        let schema = fixture.schema
        async let left = first.open(schema)
        async let right = second.open(schema)
        let outcomes = try await [left, right]
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(outcomes.filter { if case .ready = $0 { true } else { false } }.count, 2)
        try await first.close()
        try await second.close()
    }

    func testSQLiteBackupIncludesCommittedCoreDataStateAndDurableEvidence() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let artifactDigest = ArtifactContentDigest(
            digest: try SHA256Digest(hex: String(repeating: "a", count: 64))
        )
        let artifact = try ArtifactRef(
            id: ArtifactID(digest: artifactDigest, kind: ArtifactKindID("migration-test")),
            byteCount: 7,
            storageReferenceID: UUID()
        )
        let plan = try OwnerMutationPlan(
            id: UUID(),
            owner: .artifacts,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: MonotonicDeadline(
                instant: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds &+ 60_000_000_000)
            ),
            mutations: [.upsert(.artifact(artifact))]
        )
        let committed = try await store.commit(.ownerChanges(plan), expectedRevision: initialRevision)
        XCTAssertEqual(committed.disposition, CommitDisposition.committed)
        try await store.close()

        let migrationDirectory = fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let snapshot = try StoreMigrator.createProtectedSnapshot(
            of: fixture.storeURL,
            under: migrationDirectory,
            installationID: fixture.installationID,
            schema: fixture.schema,
            model: PrivateStore.makeModel(),
            authority: authority
        )
        try StoreMigrator.verifySnapshot(
            snapshot,
            schema: fixture.schema,
            installationID: fixture.installationID,
            model: PrivateStore.makeModel()
        )
        let prepared = try XCTUnwrap(StoreMigrator.readAttempt(under: migrationDirectory))
        XCTAssertEqual(prepared.phase, .snapshotPrepared)
        XCTAssertEqual(prepared.snapshotDigest, snapshot.digest)
        XCTAssertEqual(prepared.installationID, fixture.installationID.rawValue)

        let snapshotRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0006-snapshot-readback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: snapshotRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: snapshotRoot) }
        let copiedSnapshotURL = snapshotRoot.appendingPathComponent("ByStore.sqlite")
        try FileManager.default.copyItem(at: snapshot.fileURL, to: copiedSnapshotURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copiedSnapshotURL.path)
        let snapshotStore = PrivateStore(rootURL: snapshotRoot, installationID: fixture.installationID)
        _ = try await snapshotStore.open(fixture.schema)
        let snapshotArtifact = try await snapshotStore.read(
            owner: .artifacts,
            key: .artifact(artifact.id),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(snapshotArtifact, .some(.artifact(artifact)))
        try await snapshotStore.close()

        authority.close()
        let reopened = fixture.makeStore()
        let recovered = try await reopened.open(fixture.schema)
        let expectedRevision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(recovered, .ready(expectedRevision))
        XCTAssertEqual(try StoreMigrator.readAttempt(under: migrationDirectory)?.phase, .completed)
        let revision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revision.value, 1)
        try await reopened.close()
    }

    func testWALSnapshotExcludesAnUncommittedSQLiteTransaction() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        try await store.close()
        let migrationDirectory = fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)

        var writer: OpaquePointer?
        let openStatus = fixture.storeURL.path.withCString {
            sqlite3_open_v2($0, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        }
        XCTAssertEqual(openStatus, SQLITE_OK)
        guard let writer else { return XCTFail("SQLite writer connection should open.") }
        defer {
            _ = sqlite3_exec(writer, "ROLLBACK", nil, nil, nil)
            _ = sqlite3_close_v2(writer)
        }
        XCTAssertEqual(sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(writer, "CREATE TABLE BSTPST0006UncommittedProbe (value TEXT NOT NULL)", nil, nil, nil),
            SQLITE_OK
        )
        XCTAssertEqual(
            sqlite3_exec(writer, "INSERT INTO BSTPST0006UncommittedProbe(value) VALUES ('uncommitted')", nil, nil, nil),
            SQLITE_OK
        )

        let snapshot = try StoreMigrator.createProtectedSnapshot(
            of: fixture.storeURL,
            under: migrationDirectory,
            installationID: fixture.installationID,
            schema: fixture.schema,
            model: PrivateStore.makeModel(),
            authority: authority
        )
        var snapshotDB: OpaquePointer?
        let snapshotOpen = snapshot.fileURL.path.withCString {
            sqlite3_open_v2($0, &snapshotDB, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        }
        XCTAssertEqual(snapshotOpen, SQLITE_OK)
        guard let snapshotDB else { return XCTFail("SQLite snapshot should open read-only.") }
        defer { _ = sqlite3_close_v2(snapshotDB) }
        var statement: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(
                snapshotDB,
                "SELECT name FROM sqlite_master WHERE type='table' AND name='BSTPST0006UncommittedProbe'",
                -1,
                &statement,
                nil
            ),
            SQLITE_OK
        )
        guard let statement else { return XCTFail("Snapshot probe query should prepare.") }
        defer { _ = sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        XCTAssertNoThrow(try StoreMigrator.verifySnapshot(
            snapshot,
            schema: fixture.schema,
            installationID: fixture.installationID,
            model: PrivateStore.makeModel()
        ))
        authority.close()
    }

    func testSnapshotCorruptionIsRejectedWithoutChangingAuthoritativeStore() async throws {
        let fixture = try StoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let before = try await store.revision(for: fixture.scope, generations: fixture.generations)
        try await store.close()
        let migrationDirectory = fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        let snapshot = try StoreMigrator.createProtectedSnapshot(
            of: fixture.storeURL,
            under: migrationDirectory,
            installationID: fixture.installationID,
            schema: fixture.schema,
            model: PrivateStore.makeModel(),
            authority: authority
        )
        try Data("corrupt snapshot".utf8).write(to: snapshot.fileURL)
        XCTAssertThrowsError(try StoreMigrator.verifySnapshot(
            snapshot,
            schema: fixture.schema,
            installationID: fixture.installationID,
            model: PrivateStore.makeModel()
        ))
        let inspection = try StoreMigrator.inspect(
            storeURL: fixture.storeURL,
            schema: fixture.schema,
            installationID: fixture.installationID,
            model: PrivateStore.makeModel()
        )
        guard case .compatible = inspection else {
            return XCTFail("Corrupt migration metadata must not alter the independently readable source store.")
        }
        XCTAssertEqual(before.value, 0)
        authority.close()
    }

    func testInterruptedPrePromotionMigrationRecoversLastGoodStore() async throws {
        let fixture = try StoreFixture()
        let original = fixture.makeStore()
        _ = try await original.open(fixture.schema)
        let before = try await original.revision(for: fixture.scope, generations: fixture.generations)
        try await original.close()
        let migrationDirectory = fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
        _ = try StoreMigrator.createProtectedSnapshot(
            of: fixture.storeURL,
            under: migrationDirectory,
            installationID: fixture.installationID,
            schema: fixture.schema,
            model: PrivateStore.makeModel(),
            authority: authority,
            destinationVersion: 2
        )
        let attempt = try XCTUnwrap(StoreMigrator.readAttempt(under: migrationDirectory))
        _ = try StoreMigrator.record(attempt, phase: .migrationInProgress, under: migrationDirectory, authority: authority)
        authority.close()

        let restarted = fixture.makeStore()
        let readiness = try await restarted.open(fixture.schema)
        guard case .ready(let recoveredRevision) = readiness else {
            return XCTFail("A verified source that remained authoritative before promotion should reopen.")
        }
        XCTAssertEqual(recoveredRevision, before)
        XCTAssertEqual(
            try StoreMigrator.readAttempt(
                under: fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
            )?.phase,
            .recoveryCompleted
        )
        try await restarted.close()
    }
}

private final class StoreFixture {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("BSTPST0006-\(UUID().uuidString)", isDirectory: true)
    let installationID = InstallationID(UUID())
    let operation = OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID()))
    let generations = ContextGenerations()
    let schema: StoreSchema
    let scope: Scope
    let deadline: MonotonicDeadline

    init() throws {
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID()),
            version: 1,
            minimumReadableVersion: 1
        )
        scope = try Scope(installationID: installationID)
        deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
    }

    var storeURL: URL { rootURL.appendingPathComponent("ByStore.sqlite") }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID)
    }

    deinit { try? FileManager.default.removeItem(at: rootURL) }
}

private struct PreparedSyntheticMigration {
    let destinationSchema: StoreSchema
    let step: SyntheticMigrationStep
    let registry: StoreMigrationRouteRegistry
    let snapshot: StoreMigrationSnapshot
    let candidateURL: URL
    let migrationDirectoryURL: URL
    let authority: StoreMigrationAuthority
}

private final class MigrationModelBox: @unchecked Sendable {
    let model: NSManagedObjectModel

    init(_ model: NSManagedObjectModel) { self.model = model }
}

private struct MigrationMetadata: Sendable {
    let schemaID: String
    let schemaVersion: UInt32
    let installationID: String
    let revisionValue: String
    let migrationMarker: String?
}

private struct MigrationOwnerRow: Equatable, Sendable {
    let keyFingerprint: String
    let ownerCode: Int16
    let recordTypeCode: Int16
    let scopeData: Data
    let generationsData: Data
    let operationData: Data
    let recordRevision: String
    let codecVersion: Int64
    let payload: Data
}

private final class SyntheticMigrationStep: StoreMigrationStep {
    let sourceVersion: UInt32 = 1
    let destinationVersion: UInt32 = 2
    let kind: StoreMigrationStepKind
    let sourceModel: NSManagedObjectModel
    let destinationModel: NSManagedObjectModel

    init(kind: StoreMigrationStepKind = .additive) throws {
        self.kind = kind
        let sourceModel = PrivateStore.makeModel()
        let destinationModel = PrivateStore.makeModel()
        guard let metadata = destinationModel.entitiesByName["StoreMetadata"] else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let marker = NSAttributeDescription()
        marker.name = "migrationMarker"
        marker.attributeType = .stringAttributeType
        marker.isOptional = true
        metadata.properties = metadata.properties + [marker]
        metadata.versionHashModifier = "BST-PST-0006.synthetic.v2"
        destinationModel.versionIdentifiers.insert("BST-PST-0006.synthetic.v2")
        self.sourceModel = sourceModel
        self.destinationModel = destinationModel
    }

    func validatePreconditions(
        sourceURL: URL,
        installationID: InstallationID,
        schemaID: StoreSchemaID,
        sourceVersion: UInt32
    ) throws {
        let metadata = try readMigrationMetadata(at: sourceURL, model: sourceModel)
        guard sourceVersion == self.sourceVersion,
              metadata.schemaID == schemaID.rawValue.uuidString,
              metadata.schemaVersion == sourceVersion,
              metadata.installationID == installationID.rawValue.uuidString,
              UInt64(metadata.revisionValue) != nil else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
    }

    func createCandidate(from sourceURL: URL, at candidateURL: URL, model: NSManagedObjectModel) throws {
        guard model === destinationModel else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let mapping = try NSMappingModel.inferredMappingModel(
            forSourceModel: sourceModel,
            destinationModel: destinationModel
        )
        let manager = NSMigrationManager(sourceModel: sourceModel, destinationModel: destinationModel)
        try manager.migrateStore(
            from: sourceURL,
            sourceType: NSSQLiteStoreType,
            options: nil,
            with: mapping,
            toDestinationURL: candidateURL,
            destinationType: NSSQLiteStoreType,
            destinationOptions: nil
        )

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: destinationModel)
        let persistentStore = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: candidateURL,
            options: nil
        )
        defer { try? coordinator.remove(persistentStore) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        let version = destinationVersion
        let migrationKind = kind
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
            request.fetchLimit = 2
            let rows = try context.fetch(request)
            guard rows.count == 1 else { throw StoreMigrationError.invalidMigrationEvidence }
            rows[0].setValue(Int64(version), forKey: "schemaVersion")
            let marker: String
            switch migrationKind {
            case .additive: marker = "synthetic-bst-pst-0006"
            case .semantic: marker = "synthetic-bst-pst-0006-semantic"
            }
            rows[0].setValue(marker, forKey: "migrationMarker")
            try context.save()
        }
    }

    func validate(
        candidateURL: URL,
        model: NSManagedObjectModel,
        installationID: InstallationID,
        schemaID: StoreSchemaID,
        destinationVersion: UInt32
    ) throws {
        let metadata = try readMigrationMetadata(at: candidateURL, model: model)
        let ownerRows = try readMigrationOwnerRows(at: candidateURL, model: model)
        guard model === destinationModel,
              destinationVersion == self.destinationVersion,
              metadata.schemaID == schemaID.rawValue.uuidString,
              metadata.schemaVersion == destinationVersion,
              metadata.installationID == installationID.rawValue.uuidString,
              metadata.migrationMarker == expectedMarker,
              !ownerRows.isEmpty else {
            throw StoreMigrationError.invalidSnapshot
        }
    }

    private var expectedMarker: String {
        switch kind {
        case .additive: "synthetic-bst-pst-0006"
        case .semantic: "synthetic-bst-pst-0006-semantic"
        }
    }
}

private func prepareSyntheticMigration(
    in fixture: StoreFixture,
    snapshotFaults: StoreMigrationFaultPlan = .none,
    candidateFaults: StoreMigrationFaultPlan = .none,
    kind: StoreMigrationStepKind = .additive
) async throws -> PreparedSyntheticMigration {
    let store = fixture.makeStore()
    guard case .ready(let initialRevision) = try await store.open(fixture.schema) else {
        throw StoreMigrationError.invalidMigrationEvidence
    }
    let digest = ArtifactContentDigest(digest: try SHA256Digest(hex: String(repeating: "b", count: 64)))
    let artifact = try ArtifactRef(
        id: ArtifactID(digest: digest, kind: ArtifactKindID("migration-route-test")),
        byteCount: 9,
        storageReferenceID: UUID()
    )
    let plan = try OwnerMutationPlan(
        id: UUID(),
        owner: .artifacts,
        operation: fixture.operation,
        scope: fixture.scope,
        generations: fixture.generations,
        deadline: MonotonicDeadline(
            instant: MonotonicInstant(
                uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds &+ 60_000_000_000
            )
        ),
        mutations: [.upsert(.artifact(artifact))]
    )
    let receipt = try await store.commit(.ownerChanges(plan), expectedRevision: initialRevision)
    guard receipt.disposition == .committed else { throw StoreMigrationError.invalidMigrationEvidence }

    let now = DispatchTime.now().uptimeNanoseconds
    let operationDeadline = MonotonicDeadline(
        instant: MonotonicInstant(uptimeNanoseconds: now &+ 60_000_000_000)
    )
    let operationPlan = try OperationPlan(
        kind: .install,
        context: FrozenContext(
            operationID: fixture.operation.operationID,
            scope: fixture.scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: fixture.generations,
            deadline: OperationDeadline(instant: Date().addingTimeInterval(120)),
            interactionPolicy: .foreground
        ),
        requestID: RequestID(rawValue: UUID()),
        version: OperationPlanVersion(
            revision: 1,
            digest: try SHA256Digest(bytes: Data(repeating: 0x5a, count: 32))
        ),
        deadline: operationDeadline
    )
    let initialSnapshot = try OperationSnapshot(plan: operationPlan, attemptID: fixture.operation.attemptID)
    let journal = OperationJournalStore(store: store, schema: fixture.schema)
    _ = try await journal.journal(
        .admit(plan: operationPlan, initialSnapshot: initialSnapshot),
        owner: .appManagement
    )
    let transitionEvent = OperationEvent(
        operationID: operationPlan.operationID,
        attemptID: initialSnapshot.attemptID,
        expectedRevision: initialSnapshot.revision,
        payload: .transition(to: .queued, evidence: .planAdmitted(OperationPlanAdmissionEvidence(
            requestID: operationPlan.requestID,
            version: operationPlan.version,
            disposition: .accepted,
            at: MonotonicInstant(uptimeNanoseconds: now)
        )))
    )
    let queuedSnapshot = try OperationReducer().reduce(initialSnapshot, transitionEvent)
    let committedEvent = try CommittedOperationEvent(
        before: initialSnapshot,
        event: transitionEvent,
        committedSnapshot: queuedSnapshot
    )
    _ = try await journal.journal(
        .transition(before: initialSnapshot, event: transitionEvent, committedSnapshot: queuedSnapshot),
        owner: .appManagement
    )
    let replayRequest = CommittedEventReplayRequest(
        operationID: operationPlan.operationID,
        owner: .appManagement,
        scope: fixture.scope,
        generations: fixture.generations,
        after: EventSequence(rawValue: 0)
    )
    _ = try await journal.acknowledgeConsumerEvent(
        committedEvent,
        request: replayRequest,
        consumer: .widgetProjection
    )
    let cursor = try await journal.readConsumerAcknowledgement(replayRequest, consumer: .widgetProjection)
    XCTAssertEqual(cursor, queuedSnapshot.revision)
    try await store.close()

    let step = try SyntheticMigrationStep(kind: kind)
    let registry = try StoreMigrationRouteRegistry(steps: [step])
    let destinationSchema = try StoreSchema(
        id: fixture.schema.id,
        version: step.destinationVersion,
        minimumReadableVersion: fixture.schema.version
    )
    let migrationDirectoryURL = fixture.rootURL.appendingPathComponent(
        StoreMigrator.snapshotDirectoryName,
        isDirectory: true
    )
    let authority = try StoreMigrator.acquireExclusiveAuthority(in: fixture.rootURL)
    let snapshot = try StoreMigrator.createProtectedSnapshot(
        of: fixture.storeURL,
        under: migrationDirectoryURL,
        installationID: fixture.installationID,
        schema: fixture.schema,
        model: step.sourceModel,
        authority: authority,
        destinationVersion: destinationSchema.version,
        faults: snapshotFaults
    )
    let candidateURL = try StoreMigrator.createValidatedCandidate(
        from: snapshot,
        to: destinationSchema.version,
        registry: registry,
        migrationDirectoryURL: migrationDirectoryURL,
        installationID: fixture.installationID,
        schemaID: fixture.schema.id,
        authority: authority,
        faults: candidateFaults
    )
    return PreparedSyntheticMigration(
        destinationSchema: destinationSchema,
        step: step,
        registry: registry,
        snapshot: snapshot,
        candidateURL: candidateURL,
        migrationDirectoryURL: migrationDirectoryURL,
        authority: authority
    )
}

private func writeMigrationMarker(
    at url: URL,
    model: NSManagedObjectModel,
    value: String
) throws {
    try withWritableMigrationMetadata(at: url, model: model) { row in
        row.setValue(value, forKey: "migrationMarker")
    }
}

private func withWritableMigrationMetadata(
    at url: URL,
    model: NSManagedObjectModel,
    _ update: @Sendable (NSManagedObject) -> Void
) throws {
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    let store = try coordinator.addPersistentStore(
        ofType: NSSQLiteStoreType,
        configurationName: nil,
        at: url,
        options: [NSMigratePersistentStoresAutomaticallyOption: false,
                  NSInferMappingModelAutomaticallyOption: false]
    )
    defer { try? coordinator.remove(store) }
    let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    try context.performAndWait {
        let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
        request.fetchLimit = 2
        let rows = try context.fetch(request)
        guard rows.count == 1 else { throw StoreMigrationError.invalidMigrationEvidence }
        update(rows[0])
        try context.save()
    }
}

private func readMigrationMetadata(at url: URL, model: NSManagedObjectModel) throws -> MigrationMetadata {
    let markerIsPresent = model.entitiesByName["StoreMetadata"]?.attributesByName["migrationMarker"] != nil
    return try withMigrationContext(at: url, model: model) { context in
        let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
        request.fetchLimit = 2
        let rows = try context.fetch(request)
        guard rows.count == 1,
              let schemaID = rows[0].value(forKey: "schemaID") as? String,
              let schemaVersion = rows[0].value(forKey: "schemaVersion") as? NSNumber,
              let installationID = rows[0].value(forKey: "installationID") as? String,
              let revisionValue = rows[0].value(forKey: "revisionValue") as? String else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let marker = markerIsPresent ? rows[0].value(forKey: "migrationMarker") as? String : nil
        return MigrationMetadata(
            schemaID: schemaID,
            schemaVersion: UInt32(schemaVersion.int64Value),
            installationID: installationID,
            revisionValue: revisionValue,
            migrationMarker: marker
        )
    }
}

private func readMigrationOwnerRows(at url: URL, model: NSManagedObjectModel) throws -> [MigrationOwnerRow] {
    try withMigrationContext(at: url, model: model) { context in
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        let rows = try context.fetch(request)
        return try rows.map { row in
            guard let key = row.value(forKey: "keyFingerprint") as? String,
                  let ownerCode = row.value(forKey: "ownerCode") as? NSNumber,
                  let recordTypeCode = row.value(forKey: "recordTypeCode") as? NSNumber,
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let recordRevision = row.value(forKey: "recordRevision") as? String,
                  let codecVersion = row.value(forKey: "codecVersion") as? NSNumber,
                  let payload = row.value(forKey: "payload") as? Data else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
            return MigrationOwnerRow(
                keyFingerprint: key,
                ownerCode: ownerCode.int16Value,
                recordTypeCode: recordTypeCode.int16Value,
                scopeData: scopeData,
                generationsData: generationsData,
                operationData: operationData,
                recordRevision: recordRevision,
                codecVersion: codecVersion.int64Value,
                payload: payload
            )
        }.sorted { $0.keyFingerprint < $1.keyFingerprint }
    }
}

private func withMigrationContext<T: Sendable>(
    at url: URL,
    model: NSManagedObjectModel,
    _ body: @Sendable (NSManagedObjectContext) throws -> T
) throws -> T {
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    let persistentStore = try coordinator.addPersistentStore(
        ofType: NSSQLiteStoreType,
        configurationName: nil,
        at: url,
        options: [NSReadOnlyPersistentStoreOption: true]
    )
    defer { try? coordinator.remove(persistentStore) }
    let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    return try context.performAndWait { try body(context) }
}

#if os(macOS)
private func runLegacyWriter(_ executable: URL, fixture: StoreFixture, mode: String) throws -> String {
    let process = Process()
    process.executableURL = executable
    process.arguments = [fixture.rootURL.path, fixture.installationID.rawValue.uuidString,
                         fixture.schema.id.rawValue.uuidString, mode]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

private struct ExternalLockProbeResult {
    let status: Int32
    let output: String
}

private struct ExternalLockHolder {
    let process: Process
    let input: Pipe
    let output: Pipe
}

private func runExternalLockProbe(in rootURL: URL) throws -> ExternalLockProbeResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
        "-c",
        "import fcntl, os, sys; p=os.path.join(sys.argv[1], 'ByStore.migration.lock'); fd=os.open(p, os.O_CREAT|os.O_RDWR, 0o600); " +
            "\ntry:\n fcntl.flock(fd, fcntl.LOCK_EX|fcntl.LOCK_NB); print('acquired', flush=True)\n" +
            "except BlockingIOError:\n print('blocked', flush=True); raise SystemExit(73)\n",
        rootURL.path
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = Pipe()
    try process.run()
    process.waitUntilExit()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    return ExternalLockProbeResult(
        status: process.terminationStatus,
        output: String(decoding: data, as: UTF8.self)
    )
}

private func startExternalLockHolder(in rootURL: URL) throws -> ExternalLockHolder {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
        "-c",
        "import fcntl, os, sys; p=os.path.join(sys.argv[1], 'ByStore.migration.lock'); fd=os.open(p, os.O_CREAT|os.O_RDWR, 0o600); " +
            "fcntl.flock(fd, fcntl.LOCK_EX); print('acquired', flush=True); sys.stdin.readline()",
        rootURL.path
    ]
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = Pipe()
    try process.run()
    return ExternalLockHolder(process: process, input: input, output: output)
}
#endif

