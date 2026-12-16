import CoreData
import CryptoKit
import Darwin
import Foundation
import Security
import SQLite3
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class ResourceRecoveryStoreTests: XCTestCase {
    func testCanonicalIdentityCodecRejectsCorruptionAndUnsupportedEnvelopeVersion() throws {
        let fixture = try RecoveryStoreFixture()
        let identity = try fixture.identity()
        let key = RecoveryRecordCodec.key(kind: .reservation, identity: identity.stableIdentity)
        let payload = RecoveryReservationPayload(
            id: fixture.id(20), identity: identity, operation: fixture.operation,
            expectedStoreRevision: 0, recoverySessionID: fixture.id(21)
        )
        XCTAssertEqual(payload.recoverySessionID, fixture.id(21))
        let encoded = try RecoveryRecordCodec.encode(payload, kind: .reservation, key: key)
        XCTAssertEqual(try RecoveryRecordCodec.decode(RecoveryReservationPayload.self, from: encoded, kind: .reservation, key: key), payload)

        var corrupted = encoded
        corrupted[corrupted.index(before: corrupted.endIndex)] ^= 0x01
        XCTAssertThrowsError(try RecoveryRecordCodec.decode(RecoveryReservationPayload.self, from: corrupted, kind: .reservation, key: key)) {
            XCTAssertEqual(($0 as? Failure)?.code, .integrityFailure)
        }
        XCTAssertThrowsError(try RecoveryRecordCodec.decode(RecoveryReservationPayload.self, from: encoded, kind: .binding, key: key))

        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        envelope["version"] = 2
        let unsupported = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
        XCTAssertThrowsError(try RecoveryRecordCodec.decode(RecoveryReservationPayload.self, from: unsupported, kind: .reservation, key: key))
    }

    func testPhysicalAliasesAndUnknownNamespacesFailConservatively() throws {
        let fixture = try RecoveryStoreFixture()
        let known = try fixture.identity(namespace: String(repeating: "a", count: 64))
        let alias = try fixture.identity(namespace: known.namespaceDigest, resourceID: known.resourceID)
        let unknown = try fixture.identity(namespace: nil, resourceID: known.resourceID)
        let otherNamespace = try fixture.identity(namespace: String(repeating: "b", count: 64), resourceID: known.resourceID)
        XCTAssertEqual(known, alias)
        XCTAssertTrue(known.conflicts(with: unknown))
        XCTAssertTrue(known.conflicts(with: otherNamespace), "A second namespace label cannot bypass an existing fence.")

        let accountScope = try Scope(installationID: fixture.installationID, accountID: AccountID(fixture.id(71)))
        let shared = try RecoveryPhysicalResourceIdentity(
            family: .accountCredentials,
            storage: .vault,
            namespaceDigest: known.namespaceDigest,
            scope: accountScope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            resourceID: known.resourceID
        )
        XCTAssertNotEqual(known.scope, shared.scope)
        XCTAssertTrue(known.conflicts(with: shared), "A shared physical object remains fenced across owner scopes.")

        let deviceID = DeviceID(fixture.id(72))
        let deviceScope = try Scope(installationID: fixture.installationID, deviceID: deviceID)
        let currentGeneration = try RecoveryPhysicalResourceIdentity(
            family: .pairingState,
            storage: .vault,
            namespaceDigest: known.namespaceDigest,
            scope: deviceScope,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 1), pairing: PairingGeneration(rawValue: 1)),
            resourceID: fixture.id(73)
        )
        let staleGeneration = try RecoveryPhysicalResourceIdentity(
            family: .pairingState,
            storage: .vault,
            namespaceDigest: known.namespaceDigest,
            scope: deviceScope,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 1), pairing: PairingGeneration(rawValue: 2)),
            resourceID: fixture.id(73)
        )
        XCTAssertNotEqual(currentGeneration.generations, staleGeneration.generations)
        XCTAssertTrue(currentGeneration.conflicts(with: staleGeneration), "A stale generation cannot bypass a physical reservation.")

        let differentRoot = try fixture.fileIdentity(rootID: fixture.id(2), resourceID: known.resourceID)
        let anyRoot = try fixture.fileIdentity(rootID: nil, resourceID: known.resourceID)
        XCTAssertTrue(differentRoot.conflicts(with: anyRoot))
        XCTAssertTrue(anyRoot.conflicts(with: differentRoot))
        let rootAlias = try RecoveryPhysicalResourceIdentity(
            family: .backupState, storage: .files, rootID: differentRoot.rootID, scope: accountScope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 2)), resourceID: known.resourceID
        )
        XCTAssertNotEqual(differentRoot.stableIdentity, rootAlias.stableIdentity)
        XCTAssertTrue(differentRoot.conflicts(with: rootAlias))
        let independentFile = try fixture.fileIdentity(rootID: differentRoot.rootID, resourceID: fixture.id(99))
        XCTAssertFalse(differentRoot.conflicts(with: independentFile))
        XCTAssertFalse(differentRoot.conflicts(with: known))
        XCTAssertThrowsError(try fixture.identity(family: .accountCredentials)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testUnknownPresentationSecretReferenceBlocksAllPhysicalFamilies() throws {
        let fixture = try RecoveryStoreFixture()
        let unknown = SecretRef(
            id: fixture.id(74),
            owner: .appPresentation,
            purpose: .diagnosticsExport,
            scope: fixture.scope,
            generations: fixture.generations,
            protectionClass: .backupMaterial
        )
        var references = RecoveryOwnerReferenceIndex()
        references.add(unknown)
        XCTAssertEqual(references.uncertainFamilies, Set(RecoveryResourceFamily.allCases))
    }

    func testVersionUpgradePreservesRecordsAndRejectsOldAndUnknownWriters() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let legacy = fixture.makeStore()
        guard case .ready = try await legacy.open(fixture.schemaV1) else { return XCTFail("V1 writer should initialize") }
        let snapshot = try fixture.configurationSnapshot(revision: 1)
        let initial = try await legacy.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await legacy.commit(fixture.batch(record: .configuration(snapshot), operation: fixture.operation), expectedRevision: initial)
        try await legacy.close()

        let current = fixture.makeStore()
        let currentReadiness = try await current.open(fixture.schemaV2)
        guard case .ready = currentReadiness else { return XCTFail("V2 transition should complete: \(currentReadiness)") }
        let restored = try await current.read(owner: .configuration, key: .configuration(snapshot.id), scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(restored, .configuration(snapshot))
        try await current.close()

        let oldWriter = fixture.makeStore()
        let oldReadiness = try await oldWriter.open(fixture.schemaV1)
        if case .ready = oldReadiness { XCTFail("A V1 writer must never attach after V2 intent or marker") }
        let unsupportedVersion = PrivateStore.configurationWriterSchemaVersion + 1
        let unknown = try StoreSchema(id: fixture.schemaID, version: unsupportedVersion, minimumReadableVersion: 1)
        let unknownReadiness = try await fixture.makeStore().open(unknown)
        XCTAssertEqual(unknownReadiness, .unsupportedSchema(actualVersion: unsupportedVersion))
    }

    func testV1JournalReplayAndConsumerCursorSurviveWriterProtocolUpgrade() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let operationID = OperationID(rawValue: fixture.id(61))
        let attemptID = AttemptID(rawValue: fixture.id(62))
        let requestID = RequestID(rawValue: fixture.id(63))
        let version = OperationPlanVersion(
            revision: 1,
            digest: try SHA256Digest(bytes: Data(repeating: 0x61, count: 32))
        )
        let context = try FrozenContext(
            operationID: operationID,
            scope: fixture.scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: fixture.generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_800_000_000)),
            interactionPolicy: .foreground
        )
        let plan = try OperationPlan(
            kind: .install,
            context: context,
            requestID: requestID,
            version: version,
            deadline: fixture.deadline
        )
        let initial = try OperationSnapshot(plan: plan, attemptID: attemptID)
        let v1Store = fixture.makeStore()
        let v1Journal = OperationJournalStore(store: v1Store, schema: fixture.schemaV1)
        _ = try await v1Journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)

        let admissionEvidence = OperationPlanAdmissionEvidence(
            requestID: requestID,
            version: version,
            disposition: .accepted,
            at: fixture.clock.now()
        )
        let event = OperationEvent(
            operationID: operationID,
            attemptID: attemptID,
            expectedRevision: initial.revision,
            payload: .transition(to: .queued, evidence: .planAdmitted(admissionEvidence))
        )
        let queued = try OperationReducer().reduce(initial, event)
        _ = try await v1Journal.journal(
            .transition(before: initial, event: event, committedSnapshot: queued),
            owner: .appManagement
        )

        let replayRequest = CommittedEventReplayRequest(
            operationID: operationID,
            owner: .appManagement,
            scope: fixture.scope,
            generations: fixture.generations,
            after: EventSequence(rawValue: 0)
        )
        let v1Outbox = CommittedEventOutbox(journal: v1Journal)
        guard case .events(let v1Page) = try await v1Outbox.replay(replayRequest),
              let v1Event = v1Page.events.first else {
            return XCTFail("V1 must provide the committed event before upgrade.")
        }
        guard case .acknowledged(let v1Cursor) = try await v1Journal.acknowledgeConsumerEvent(
            v1Event,
            request: replayRequest,
            consumer: .notifications
        ) else {
            return XCTFail("V1 consumer acknowledgement must be durably accepted.")
        }
        XCTAssertEqual(v1Cursor, EventSequence(rawValue: 1))
        let v1PersistedCursor = try await v1Journal.readConsumerAcknowledgement(replayRequest, consumer: .notifications)
        XCTAssertEqual(v1PersistedCursor, v1Cursor)
        try await v1Store.close()

        let v2Store = fixture.makeStore()
        guard case .ready = try await v2Store.open(fixture.schemaV2) else {
            return XCTFail("V2 protocol transition should preserve the V1 journal.")
        }
        let v2Journal = OperationJournalStore(store: v2Store, schema: fixture.schemaV2)
        let v2Outbox = CommittedEventOutbox(journal: v2Journal)
        guard case .events(let v2Page) = try await v2Outbox.replay(replayRequest) else {
            return XCTFail("V2 must replay the same committed V1 event.")
        }
        XCTAssertEqual(v2Page, v1Page)
        let v2PersistedCursor = try await v2Journal.readConsumerAcknowledgement(replayRequest, consumer: .notifications)
        XCTAssertEqual(v2PersistedCursor, v1Cursor)
        try await v2Store.close()

        let v3 = try StoreSchema(
            id: fixture.schemaID, version: PrivateStore.generationAdmissionWriterSchemaVersion, minimumReadableVersion: 1
        )
        let v3Store = fixture.makeStore()
        guard case .ready = try await v3Store.open(v3) else {
            return XCTFail("V3 must preserve the V2 journal and outbox.")
        }
        let v3Journal = OperationJournalStore(store: v3Store, schema: v3)
        let v3Outbox = CommittedEventOutbox(journal: v3Journal)
        guard case .events(let v3Page) = try await v3Outbox.replay(replayRequest) else {
            return XCTFail("V3 must replay the same committed event.")
        }
        XCTAssertEqual(v3Page, v1Page)
        let v3Cursor = try await v3Journal.readConsumerAcknowledgement(replayRequest, consumer: .notifications)
        XCTAssertEqual(v3Cursor, v1Cursor)
        try await v3Store.close()
    }

    func testUnauthorizedCallerCannotActivateV2Protocol() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let legacy = fixture.makeStore()
        guard case .ready = try await legacy.open(fixture.schemaV1) else { return XCTFail("V1 should initialize") }
        try await legacy.close()

        let unregistered = PrivateStore(
            rootURL: fixture.rootURL,
            installationID: fixture.installationID,
            clock: fixture.clock,
            writerAuthorized: false
        )
        let rejected = try await unregistered.open(fixture.schemaV2)
        if case .ready = rejected { XCTFail("An unregistered caller must not activate V2.") }

        let stillV1 = fixture.makeStore()
        guard case .ready = try await stillV1.open(fixture.schemaV1) else {
            return XCTFail("V1 remains usable after an unauthorized transition attempt.")
        }
        try await stillV1.close()
    }

    func testLegacyWriterProcessCannotOpenV2AndProbeEntryPointIsIsolated() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let v1Store = fixture.makeStore()
        guard case .ready = try await v1Store.open(fixture.schemaV1) else { return XCTFail("V1 should initialize") }
        try await v1Store.close()

        let v2Store = fixture.makeStore()
        guard case .ready = try await v2Store.open(fixture.schemaV2) else { return XCTFail("V2 transition should complete") }
        try await v2Store.close()

        let probe = try runWriterProbe("legacy-writer", fixture: fixture)
        XCTAssertEqual(probe.status, 0, "Separate legacy-shaped writer probe failed: \(probe.output)")
    }

    func testProcessExitAfterReservationSaveRestoresFenceBeforeAdmission() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let probe = try runWriterProbe("exit-after-save", fixture: fixture)
        XCTAssertEqual(probe.status, 47, probe.output)
        guard probe.status == 47 else { return }
        let restarted = fixture.makeStore()
        guard case .ready = try await restarted.open(fixture.schemaV2) else { return XCTFail("Restart failed") }
        let identity = try fixture.identity()
        let revision = try await restarted.recoveryStoreRevision(schema: fixture.schemaV2)
        XCTAssertEqual(revision.value, 1)
        try await expectFailure(.userRejected) { try await fixture.validateAdmission(identity) }
        try await restarted.close()
    }

    func testInFlightPhysicalAdmissionKeepsCrossProcessLockAfterStoreDeinit() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        var store: PrivateStore? = fixture.makeStore()
        guard case .ready = try await store?.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        weak let owner = store
        let ready = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        let borrower = Task.detached {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: fixture.scope, requireLoaded: true) { _ in
                ready.continuation.yield()
                ready.continuation.finish()
                guard release.wait(timeout: .now() + .seconds(20)) == .success else { throw ProbeFailure.timeout }
            }
        }
        defer { release.signal() }
        var notifications = ready.stream.makeAsyncIterator()
        _ = await notifications.next()
        store = nil
        XCTAssertNil(owner)
        let locked = try runWriterProbe("expect-store-lock", fixture: fixture)
        XCTAssertEqual(locked.status, 0, locked.output)
        release.signal()
        try await borrower.value
        try await expectFailure(.unavailable) { try await fixture.validateAdmission(fixture.identity()) }
        let released = try runWriterProbe("expect-store-ready", fixture: fixture)
        XCTAssertEqual(released.status, 0, released.output)
    }

    private func runWriterProbe(_ mode: String, fixture: RecoveryStoreFixture) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [
            "xctest", "-XCTest", "ResourceRecoveryStoreTests/testWriterProbeSubprocessEntryPoint",
            Bundle(for: type(of: self)).bundleURL.path
        ]
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "BYSTORE_PST0011_PROBE_MODE": mode,
            "BYSTORE_PST0011_PROBE_ROOT": fixture.rootURL.path,
            "BYSTORE_PST0011_PROBE_INSTALLATION": fixture.installationID.rawValue.uuidString,
            "BYSTORE_PST0011_PROBE_SCHEMA": fixture.schemaID.rawValue.uuidString
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, result)
    }

    func testWriterProbeSubprocessEntryPoint() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = environment["BYSTORE_PST0011_PROBE_MODE"] else { return }
        let path = try XCTUnwrap(environment["BYSTORE_PST0011_PROBE_ROOT"])
        let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let prefix = "BSTPST0011-"
        guard root.deletingLastPathComponent().path == temporary.path,
              root.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(root.lastPathComponent.dropFirst(prefix.count))) != nil else {
            return XCTFail("Probe must use an isolated test store")
        }
        let installation = try XCTUnwrap(environment["BYSTORE_PST0011_PROBE_INSTALLATION"].flatMap(UUID.init(uuidString:)))
        let schemaID = try XCTUnwrap(environment["BYSTORE_PST0011_PROBE_SCHEMA"].flatMap(UUID.init(uuidString:)))
        let fixture = try RecoveryStoreFixture(
            rootURL: root, installationID: InstallationID(rawValue: installation), schemaID: StoreSchemaID(rawValue: schemaID)
        )
        if mode == "exit-after-save" {
            let writer = fixture.makeStore(afterReservationSave: { Darwin._exit(47) })
            guard case .ready = try await writer.open(fixture.schemaV2) else { return XCTFail("Probe V2 setup failed") }
            let revision = try await writer.recoveryStoreRevision(schema: fixture.schemaV2)
            _ = try await fixture.reserve(fixture.identity(), in: writer, expected: revision)
            return XCTFail("The probe did not stop at the durable save")
        }
        let writer = fixture.makeStore()
        switch mode {
        case "legacy-writer":
            let readiness = try await writer.open(fixture.schemaV1)
            XCTAssertEqual(readiness, .unsupportedSchema(actualVersion: 2))
        case "expect-store-lock":
            guard case .unavailable = try await writer.open(fixture.schemaV2) else {
                return XCTFail("The other process must retain exclusive writer authority")
            }
        case "expect-store-ready":
            guard case .ready = try await writer.open(fixture.schemaV2) else { return XCTFail("The lock was not released") }
            try await writer.close()
        default:
            XCTFail("Unknown probe mode")
        }
    }

    func testAttachedV1CoordinatorDelaysUpgradeAndTornMarkerRecoversBoundedly() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let legacy = fixture.makeStore()
        guard case .ready = try await legacy.open(fixture.schemaV1) else { return XCTFail("V1 writer should initialize") }

        let blocked = fixture.makeStore()
        let blockedReadiness = try await blocked.open(fixture.schemaV2)
        XCTAssertEqual(blockedReadiness, .migrationRequired(actualVersion: 1))
        try await legacy.close()

        let interrupted = fixture.makeStore(migrationFaults: StoreMigrationFaultPlan(point: .writerUpgradeAfterMarker))
        let interruptedReadiness = try await interrupted.open(fixture.schemaV2)
        XCTAssertEqual(interruptedReadiness, .migrationRequired(actualVersion: 1))
        let oldWriter = fixture.makeStore()
        let oldReadiness = try await oldWriter.open(fixture.schemaV1)
        if case .ready = oldReadiness { XCTFail("A V1 writer must never attach after V2 intent or marker") }

        for _ in 0..<3 {
            let recovered = fixture.makeStore()
            guard case .ready = try await recovered.open(fixture.schemaV2) else {
                return XCTFail("V2 restart reconciliation must converge without replaying owner writes")
            }
            try await recovered.close()
        }
    }

    func testDurableIntentAndPreMarkerFaultsLeaveV1AuthoritativeAndResume() async throws {
        for point in [StoreMigrationFaultPoint.writerUpgradeAfterSnapshot, .writerUpgradeAfterIntent, .writerUpgradeBeforeMarker] {
            let fixture = try RecoveryStoreFixture()
            defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
            let legacy = fixture.makeStore()
            guard case .ready = try await legacy.open(fixture.schemaV1) else { return XCTFail("V1 should initialize") }
            let snapshot = try fixture.configurationSnapshot(revision: UInt64(point == .writerUpgradeAfterIntent ? 81 : 82))
            let revision = try await legacy.revision(for: fixture.scope, generations: fixture.generations)
            _ = try await legacy.commit(fixture.batch(record: .configuration(snapshot), operation: fixture.operation), expectedRevision: revision)
            try await legacy.close()

            let interrupted = fixture.makeStore(migrationFaults: StoreMigrationFaultPlan(point: point))
            let readiness = try await interrupted.open(fixture.schemaV2)
            XCTAssertEqual(readiness, .migrationRequired(actualVersion: 1), "Fault point: \(point)")
            let inspection = try StoreMigrator.inspect(
                storeURL: fixture.rootURL.appendingPathComponent(StoreMigrator.storeFileName),
                schema: fixture.schemaV1,
                installationID: fixture.installationID,
                model: PrivateStore.makeModel()
            )
            if case .compatible = inspection {} else {
                XCTFail("The durable V2 marker must remain absent before its atomic transition: \(point)")
            }
            let intent = try StoreMigrator.readAttempt(
                under: fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName)
            )
            XCTAssertTrue(intent?.recoveryPhase?.hasPrefix("writer-protocol-v1-v2-") == true)
            let oldShape = fixture.makeStore()
            let oldResult = try await oldShape.open(fixture.schemaV1)
            XCTAssertEqual(oldResult, .migrationRequired(actualVersion: 1))
            XCTAssertEqual(
                try StoreMigrator.readAttempt(under: fixture.rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName)),
                intent
            )
            let unreadableSource = try StoreSchema(id: fixture.schemaID, version: 2, minimumReadableVersion: 2)
            let incompatible = try await fixture.makeStore().open(unreadableSource)
            XCTAssertEqual(incompatible, .migrationRequired(actualVersion: 1))

            let resumed = fixture.makeStore()
            guard case .ready = try await resumed.open(fixture.schemaV2) else {
                return XCTFail("V2 must resume the durable intent at \(point)")
            }
            let restored = try await resumed.read(
                owner: .configuration,
                key: .configuration(snapshot.id),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTAssertEqual(restored, .configuration(snapshot))
            try await resumed.close()
        }
    }

    func testReservationCASFencesOwnerReferencesAndRestoresAfterRestart() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 writer should initialize") }
        let artifact = try fixture.artifact()
        let physical = try fixture.identity(namespace: nil, resourceID: artifact.storageReferenceID, family: .artifactFiles)
        let initialStoreRevision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        let reservedRevision = try await store.reserveRecoveryResource(
            physical, id: fixture.id(44), operation: fixture.operation,
            expectedStoreRevision: initialStoreRevision, recoverySessionID: fixture.id(43), schema: fixture.schemaV2
        )
        XCTAssertEqual(reservedRevision.value, initialStoreRevision.value + 1)

        do {
            _ = try await store.reserveRecoveryResource(
                physical, id: fixture.id(45), operation: fixture.operation,
                expectedStoreRevision: initialStoreRevision, recoverySessionID: fixture.id(43), schema: fixture.schemaV2
            )
            XCTFail("A stale store revision must not reserve the resource twice")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let nextOperation = fixture.operationFor(90)
        let currentOwnerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        do {
            _ = try await store.commit(fixture.batch(record: .artifact(artifact), operation: nextOperation), expectedRevision: currentOwnerRevision)
            XCTFail("A same-identity owner write must be denied by the physical reservation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await store.close()

        let restarted = fixture.makeStore()
        guard case .ready = try await restarted.open(fixture.schemaV2) else { return XCTFail("V2 restart should restore the reservation") }
        do {
            _ = try await restarted.commit(fixture.batch(record: .artifact(artifact), operation: fixture.operationFor(91)), expectedRevision: currentOwnerRevision)
            XCTFail("Restarted writer must restore the fence before accepting owner writes")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let recovery = try ResourceRecoveryStore(store: restarted, schema: fixture.schemaV2, clock: fixture.clock)
        let view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: fixture.installationID, deadline: fixture.deadline))
        let query = try RecoveryInventoryQuery(view: view, target: .partitions)
        let page = try await recovery.partitions(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(page.end, .incomplete(.unavailable), "Missing PST-0013/0014 authorities must not imply empty complete coverage")
        do {
            let proposal = try fixture.cleanupProposal(view: view, artifact: artifact, operation: fixture.operationFor(92))
            _ = try await recovery.proposeCleanup(proposal)
            XCTFail("PST-0011 must not enable cleanup without owner and inventory authorities")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        await recovery.endRecovery(view)
        try await restarted.close()

        let v4 = try StoreSchema(
            id: fixture.schemaID, version: PrivateStore.configurationRegistryWriterSchemaVersion, minimumReadableVersion: 1
        )
        let interrupted = fixture.makeStore(migrationFaults: StoreMigrationFaultPlan(point: .writerUpgradeAfterMarker))
        guard case .migrationRequired = try await interrupted.open(v4) else {
            return XCTFail("V4 may reopen only after reconciling the exact marker and genesis.")
        }
        let oldWriter = fixture.makeStore()
        guard case .unsupportedSchema(actualVersion: 3) = try await oldWriter.open(fixture.schemaV2) else {
            return XCTFail("A restart after the V3 marker must not admit a V2 writer.")
        }
        let upgraded = fixture.makeStore()
        guard case .ready(let upgradeRevision) = try await upgraded.open(v4) else {
            return XCTFail("V4 must restore fences written in the V2 revision domain.")
        }
        XCTAssertEqual(upgradeRevision.value, reservedRevision.value + 2)
        let upgradedScopeRevision = try await upgraded.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(upgradedScopeRevision.value, currentOwnerRevision.value)
        do {
            _ = try await upgraded.commit(
                fixture.batch(record: .artifact(artifact), operation: fixture.operationFor(93)),
                expectedRevision: upgradedScopeRevision
            )
            XCTFail("The V4 migration must preserve V2 physical reservation admission.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await upgraded.close()
    }

    func testConcurrentReservationsUseSingleCASWinner() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 writer should initialize") }
        let identity = try fixture.identity()
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        let outcomes = await withTaskGroup(of: String.self, returning: [String].self) { group in
            group.addTask {
                do {
                    _ = try await store.reserveRecoveryResource(identity, id: fixture.id(51), operation: fixture.operation,
                                                                 expectedStoreRevision: revision, recoverySessionID: fixture.id(50),
                                                                 schema: fixture.schemaV2)
                    return "success"
                } catch let failure as Failure { return "failure:\(failure.code.rawValue)" }
                catch { return "error:\(error)" }
            }
            group.addTask {
                do {
                    _ = try await store.reserveRecoveryResource(identity, id: fixture.id(52), operation: fixture.operation,
                                                                 expectedStoreRevision: revision, recoverySessionID: fixture.id(50),
                                                                 schema: fixture.schemaV2)
                    return "success"
                } catch let failure as Failure { return "failure:\(failure.code.rawValue)" }
                catch { return "error:\(error)" }
            }
            var values: [String] = []
            for await value in group { values.append(value) }
            return values
        }
        XCTAssertEqual(outcomes.filter { $0 == "success" }.count, 1, "Outcomes: \(outcomes)")
        try await store.close()
    }

    func testOwnerReferencesFenceReservationBeforeAndAfterTheBindingIndexExists() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let writer = fixture.makeStore()
        let vault = try RecoveryVaultFixture(store: fixture)
        let credential = SecretRef(
            id: fixture.id(111), owner: .accounts, purpose: .accountCredential,
            scope: vault.authorization.scope, generations: vault.authorization.generations, protectionClass: .accountCredential
        )
        let target = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(credential))
        let account = try vault.accountRecord(credential)
        let scope = credential.scope
        let generations = credential.generations
        guard case .ready = try await writer.open(fixture.schemaV1) else { return XCTFail("V1 setup failed") }
        let v1Revision = try await writer.revision(for: scope, generations: generations)
        let batch = try fixture.batch(record: .account(account), operation: fixture.operation, scope: scope, generations: generations)
        _ = try await writer.commit(batch, expectedRevision: v1Revision)
        try await writer.close()

        let v2 = fixture.makeStore()
        guard case .ready = try await v2.open(fixture.schemaV2) else {
            return XCTFail("A V1 owner commit must not produce incompatible recovery rows")
        }
        let unindexedRevision = try await v2.recoveryStoreRevision(schema: fixture.schemaV2)
        try await expectFailure(.userRejected) { try await fixture.reserve(target, in: v2, expected: unindexedRevision) }
        let accountRevision = try await v2.revision(for: scope, generations: generations)
        let update = try fixture.batch(record: .account(account), operation: fixture.operationFor(116), scope: scope, generations: generations)
        _ = try await v2.commit(update, expectedRevision: accountRevision)
        let indexedRevision = try await v2.recoveryStoreRevision(schema: fixture.schemaV2)
        try await expectFailure(.userRejected) { try await fixture.reserve(target, in: v2, expected: indexedRevision) }
        try await v2.close()
    }

    func testOpaqueOwnerFileHandlePreventsReservationForAnotherPhysicalID() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let artifact = try fixture.artifact()
        let ownerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact), operation: fixture.operation), expectedRevision: ownerRevision)
        let candidate = try fixture.fileIdentity(rootID: fixture.id(120), resourceID: fixture.id(121))
        XCTAssertNotEqual(candidate.resourceID, artifact.storageReferenceID)
        let start = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        try await expectFailure(.userRejected) { try await fixture.reserve(candidate, in: store, expected: start) }
        // Uncertainty about a file does not cover an independently identified Vault item.
        _ = try await fixture.reserve(fixture.identity(), in: store, expected: start)
        try await store.close()
    }

    func testDuplicateReservationIDOrPhysicalAliasRejectsAtFreshRevision() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let initial = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        let physical = try fixture.fileIdentity(rootID: fixture.id(122), resourceID: fixture.id(123))
        let next = try await fixture.reserve(physical, in: store, expected: initial)
        let alias = try fixture.fileIdentity(rootID: nil, resourceID: physical.resourceID)
        try await expectFailure(.userRejected) { try await fixture.reserve(alias, in: store, expected: next, id: 45) }
        let relabelled = try fixture.fileIdentity(rootID: fixture.id(127), resourceID: physical.resourceID)
        try await expectFailure(.userRejected) { try await fixture.reserve(relabelled, in: store, expected: next, id: 45) }
        let independent = try fixture.fileIdentity(rootID: physical.rootID, resourceID: fixture.id(124))
        try await expectFailure(.userRejected) { try await fixture.reserve(independent, in: store, expected: next) }
        let observed = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        XCTAssertEqual(observed, next)
        _ = try await fixture.reserve(independent, in: store, expected: next, id: 45)
        let older = fixture.makeStore()
        let rejected = try await older.open(fixture.schemaV1)
        XCTAssertEqual(rejected, .unsupportedSchema(actualVersion: 2))
        try await expectFailure(.userRejected) { try await fixture.validateAdmission(physical) }
        try await fixture.validateAdmission(fixture.identity())
        try await store.close()
    }

    func testVaultChecksDerivedReferenceAndPreviouslyIssuedBorrowBeforeLending() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let vault = try RecoveryVaultFixture(store: fixture)
        let backend = RecoveryVaultKeychain()
        let adapter = try ScopedVault(keychain: backend, clock: fixture.clock, inputAccess: vault)
        let command = VaultCommand.store(vault.input, protectionClass: .accountCredential)
        let stored = try await adapter.vault(command, authorization: vault.authorization)
        guard case .stored(let reference) = stored.outcome else { return XCTFail("Vault setup did not derive a reference") }
        XCTAssertNotEqual(reference.id, vault.input.id)
        let borrowCommand = VaultCommand.borrow(reference, operation: fixture.operation, leaseDeadline: fixture.deadline)
        let borrowed = try await adapter.vault(borrowCommand, authorization: vault.authorization)
        guard case .borrowed(let lease) = borrowed.outcome else { return XCTFail("Vault setup did not issue a lease") }
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        _ = try await fixture.reserve(XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference)), in: store, expected: revision)
        try await expectFailure(.userRejected) { try await adapter.vault(command, authorization: vault.authorization) }
        try await expectFailure(.userRejected) {
            try await adapter.withBorrowedSecret(lease, authorization: vault.authorization) { _ in
                XCTFail("A pre-existing lease must not lend protected bytes after fencing")
            }
        }
        XCTAssertEqual(backend.addCalls, 1)
        _ = try await adapter.vault(.release(lease), authorization: vault.authorization)
        try await store.close()
    }

    func testFileBorrowAndOpaqueSourceCannotCrossReservation() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let files = try RecoveryFilesFixture(store: fixture)
        let adapter = files.makeAdapter()
        let staged = try await files.stage(fixture.id(125), using: adapter)
        let promoted = try await adapter.files(.promote(staged, expectedRevision: staged.revision), authorization: files.scope)
        guard case .promoted(let file) = promoted.outcome else { return XCTFail("File was not promoted") }
        let read = try await adapter.files(.read(file, leaseDeadline: fixture.deadline), authorization: files.scope)
        guard case .readLease(let lease) = read.outcome else { return XCTFail("Read lease was not issued") }
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        _ = try await fixture.reserve(XCTUnwrap(RecoveryPhysicalResourceIdentity.from(file)), in: store, expected: revision)
        try await expectFailure(.userRejected) {
            try await adapter.withBorrowedFile(lease, authorization: files.scope) { _ in
                XCTFail("An issued lease cannot lend fenced bytes")
            }
        }
        try await expectFailure(.userRejected) { try await files.stage(fixture.id(126), using: adapter) }
        try await store.close()
    }

    func testOpeningAnotherRootSessionPreservesAnAbandonedReservedStage() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let files = try RecoveryFilesFixture(store: fixture)
        let adapter = files.makeAdapter()
        let staged = try await files.stage(fixture.id(130), using: adapter)
        let promoted = try await adapter.files(.promote(staged, expectedRevision: staged.revision), authorization: files.scope)
        guard case .promoted(let unrelated) = promoted.outcome else { return XCTFail("Independent file was not promoted") }
        let abandoned = try await files.stage(fixture.id(131), using: files.makeAdapter())
        let candidate = try files.candidateURL(id: abandoned.id)
        let initialBytes = try Data(contentsOf: candidate.appendingPathComponent("data"))
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        _ = try await fixture.reserve(XCTUnwrap(RecoveryPhysicalResourceIdentity.from(abandoned)), in: store, expected: revision)
        let read = try await files.makeAdapter().files(.read(unrelated, leaseDeadline: fixture.deadline), authorization: files.scope)
        guard case .readLease = read.outcome else { return XCTFail("An independent exact read should remain available") }
        XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("data")), initialBytes)
        try await store.close()
    }

    func testV2MarkerRejectsMalformedJournalPayloadInsideValidEnvelope() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let legacy = fixture.makeStore()
        let journal = OperationJournalStore(store: legacy, schema: fixture.schemaV1)
        let snapshot = try fixture.operationSnapshot()
        _ = try await journal.journal(.admit(plan: snapshot.plan, initialSnapshot: snapshot), owner: .appManagement)
        try await legacy.close()
        let malformed = try JournalStorageCodec.encode(JournalStorageEnvelope(kind: .operation, payload: Data("{}".utf8)))
        let hex = malformed.map { String(format: "%02x", $0) }.joined()
        try fixture.executeSQLite("UPDATE ZOWNERRECORD SET ZPAYLOAD = X'\(hex)' WHERE ZRECORDTYPECODE = 101")
        let next = fixture.makeStore()
        guard case .corrupt = try await next.open(fixture.schemaV2) else {
            return XCTFail("A valid envelope cannot authorize a marker over a malformed body")
        }
        let inspection = try StoreMigrator.inspect(
            storeURL: fixture.rootURL.appendingPathComponent(StoreMigrator.storeFileName),
            schema: fixture.schemaV1, installationID: fixture.installationID, model: PrivateStore.makeModel()
        )
        guard case .compatible = inspection else { return XCTFail("Invalid journal evidence must leave the V1 marker intact") }
    }

    func testRestartRejectsAnUnknownRecoveryRowKind() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let identity = try fixture.identity()
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        _ = try await fixture.reserve(identity, in: store, expected: revision)
        try await store.close()
        try fixture.executeSQLite("UPDATE ZOWNERRECORD SET ZRECORDTYPECODE = 127 WHERE ZRECORDTYPECODE = 113")
        let restarted = fixture.makeStore()
        if case .ready = try await restarted.open(fixture.schemaV2) {
            XCTFail("An unknown recovery row must never restore an empty fence set")
        }
        try await expectFailure(.unavailable) { try await fixture.validateAdmission(identity) }
    }

    func testAdmissionBarrierDrainsInFlightOperationsAndRechecksCancellation() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        let identity = try fixture.identity()
        let gate = PrivateStoreProcessGate.shared
        let ready = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        let inFlight = Task.detached {
            try await gate.withResourceAdmission(scope: fixture.scope, requireLoaded: true) { _ in
                ready.continuation.yield()
                ready.continuation.finish()
                guard release.wait(timeout: .now() + .seconds(20)) == .success else { throw ProbeFailure.timeout }
            }
        }
        var notifications = ready.stream.makeAsyncIterator()
        _ = await notifications.next()
        let reservation = Task { try await fixture.reserve(identity, in: store, expected: revision) }
        await gate.waitForResourceDrainForTesting()
        reservation.cancel()
        release.signal()
        try await inFlight.value
        try await expectFailure(.cancelled) { try await reservation.value }
        let durable = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        XCTAssertEqual(durable, revision)
        try await store.close()
    }

    func testWaitingResourceCannotCrossTheSaveToPublicationBoundary() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let saved = PrivateStoreOpenBarrier()
        let store = fixture.makeStore(afterReservationSave: { await saved.pauseIfRequested() })
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        let artifact = try fixture.artifact()
        let identity = try fixture.fileIdentity(rootID: fixture.id(146), resourceID: artifact.storageReferenceID)
        let ownerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let batch = try fixture.batch(record: .artifact(artifact), operation: fixture.operation)
        let gate = PrivateStoreProcessGate.shared
        let reservation = Task { try await fixture.reserve(identity, in: store, expected: revision) }
        await saved.waitUntilEntered()
        let writer = Task {
            try await gate.withResourceAdmission(scope: fixture.scope, requireLoaded: true) { token in
                try token.validate(identity, scope: fixture.scope)
                XCTFail("A physical writer crossed the reservation fence")
            }
        }
        await gate.waitForQueuedEntryForTesting()
        let ownerWrite = Task { try await store.commit(batch, expectedRevision: ownerRevision) }
        reservation.cancel() // Commit already happened, so publication still must run.
        await saved.release()
        let receipt = try await reservation.value
        XCTAssertEqual(receipt.value, revision.value + 1)
        try await expectFailure(.userRejected) { try await writer.value }
        try await expectFailure(.userRejected) { try await ownerWrite.value }
        try await store.close()
    }

    func testMissingPostSaveResultDisablesPhysicalAdmissionUntilDurableRestart() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore(afterReservationSave: { throw ProbeFailure.lostResult })
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        let identity = try fixture.identity()
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        try await expectFailure(.unknownOutcome) { try await fixture.reserve(identity, in: store, expected: revision) }
        try await expectFailure(.unavailable) { try await fixture.validateAdmission(identity) }
        try await store.close()

        let restarted = fixture.makeStore()
        guard case .ready = try await restarted.open(fixture.schemaV2) else { return XCTFail("Durable fence was not restored") }
        let current = try await restarted.recoveryStoreRevision(schema: fixture.schemaV2)
        XCTAssertEqual(current.value, revision.value + 1)
        try await expectFailure(.userRejected) { try await fixture.validateAdmission(identity) }
        try await expectFailure(.staleGeneration) { try await fixture.reserve(identity, in: restarted, expected: revision) }
        try await restarted.close()
    }

    func testSQLiteReservationSaveFailureRollsBackTogetherAndRequiresReload() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let seed = fixture.makeStore()
        guard case .ready = try await seed.open(fixture.schemaV2) else { return XCTFail("V2 setup failed") }
        try await seed.close()
        try fixture.executeSQLite("""
            CREATE TRIGGER deny_test_reservation BEFORE INSERT ON ZOWNERRECORD
            WHEN NEW.ZRECORDTYPECODE = 113 BEGIN SELECT RAISE(ABORT, 'synthetic reservation write failure'); END
            """)
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schemaV2) else { return XCTFail("V2 open failed") }
        let identity = try fixture.identity()
        let revision = try await store.recoveryStoreRevision(schema: fixture.schemaV2)
        try await expectFailure(.unknownOutcome) { try await fixture.reserve(identity, in: store, expected: revision) }
        try await expectFailure(.unavailable) { try await fixture.validateAdmission(identity) }
        try await store.close()
        try fixture.executeSQLite("DROP TRIGGER deny_test_reservation")
        let restarted = fixture.makeStore()
        guard case .ready = try await restarted.open(fixture.schemaV2) else { return XCTFail("V2 restart failed") }
        let durable = try await restarted.recoveryStoreRevision(schema: fixture.schemaV2)
        XCTAssertEqual(durable, revision)
        try await fixture.validateAdmission(identity)
        _ = try await fixture.reserve(identity, in: restarted, expected: durable)
        try await expectFailure(.userRejected) { try await fixture.validateAdmission(identity) }
        try await restarted.close()
    }
}

private struct RecoveryStoreFixture: Sendable {
    let rootURL: URL
    let installationID: InstallationID
    let scope: Scope
    let generations = ContextGenerations()
    let schemaID: StoreSchemaID
    let clock = RecoveryStoreClock(instant: MonotonicInstant(uptimeNanoseconds: 100))
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
    let operation: OperationIdentity
    let schemaV1: StoreSchema
    let schemaV2: StoreSchema

    init(
        rootURL: URL? = nil,
        installationID: InstallationID = InstallationID(rawValue: UUID()),
        schemaID: StoreSchemaID = StoreSchemaID(rawValue: UUID())
    ) throws {
        self.rootURL = rootURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0011-\(UUID().uuidString)", isDirectory: true)
        self.installationID = installationID
        self.schemaID = schemaID
        scope = try Scope(installationID: installationID)
        operation = OperationIdentity(operationID: OperationID(Self.id(1)), attemptID: AttemptID(Self.id(2)),
                                      requestID: RequestID(Self.id(3)))
        schemaV1 = try StoreSchema(id: schemaID, version: 1, minimumReadableVersion: 1)
        schemaV2 = try StoreSchema(id: schemaID, version: 2, minimumReadableVersion: 1)
    }

    func id(_ value: UInt8) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[15] = value
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static func id(_ value: UInt8) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[15] = value
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func operationFor(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(id(value)), attemptID: AttemptID(id(value &+ 1)),
                          requestID: RequestID(id(value &+ 2)))
    }

    func makeStore(
        migrationFaults: StoreMigrationFaultPlan = .none,
        afterReservationSave: (@Sendable () async throws -> Void)? = nil
    ) -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock,
                     migrationFaults: migrationFaults, afterReservationSave: afterReservationSave)
    }

    func identity(
        namespace: String? = String(repeating: "a", count: 64),
        resourceID: UUID? = nil,
        family: RecoveryResourceFamily = .backupState
    ) throws -> RecoveryPhysicalResourceIdentity {
        try RecoveryPhysicalResourceIdentity(
            family: family, storage: family == .artifactFiles ? .files : .vault,
            namespaceDigest: family == .artifactFiles ? nil : namespace,
            scope: scope, generations: generations, resourceID: resourceID ?? id(11)
        )
    }

    func reserve(
        _ identity: RecoveryPhysicalResourceIdentity, in store: PrivateStore, expected: StoreRevision, id: UInt8 = 44
    ) async throws -> StoreRevision {
        try await store.reserveRecoveryResource(
            identity, id: self.id(id), operation: operation, expectedStoreRevision: expected,
            recoverySessionID: self.id(100), schema: schemaV2
        )
    }

    func validateAdmission(_ identity: RecoveryPhysicalResourceIdentity) async throws {
        try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: scope, requireLoaded: true) { token in
            try token.validate(identity, scope: scope)
        }
    }

    func executeSQLite(_ sql: String) throws {
        var database: OpaquePointer?
        let path = rootURL.appendingPathComponent(StoreMigrator.storeFileName).path
        let opened = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ProbeFailure.sqlite
        }
    }

    func fileIdentity(rootID: UUID?, resourceID: UUID) throws -> RecoveryPhysicalResourceIdentity {
        try RecoveryPhysicalResourceIdentity(family: .artifactFiles, storage: .files, rootID: rootID,
                                             scope: scope, generations: generations, resourceID: resourceID)
    }

    func configurationSnapshot(revision: UInt64) throws -> ConfigSnapshot {
        let settingScope = try SettingScope(identity: scope)
        let id = ConfigSnapshotID(scope: scope, schemaVersion: 1, revision: ConfigurationRevision(rawValue: revision))
        return try ConfigSnapshot(id: id, scope: settingScope, settings: [])
    }

    func artifact() throws -> ArtifactRef {
        let digest = try SHA256Digest(bytes: Data(repeating: 0x6A, count: 32))
        return try ArtifactRef(id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(rawValue: "ipa")),
                              byteCount: 128, storageReferenceID: id(31))
    }

    func batch(
        record: OwnerStoreRecord, operation: OperationIdentity,
        scope: Scope? = nil, generations: ContextGenerations? = nil
    ) throws -> OwnerMutationBatch {
        let plan = try OwnerMutationPlan(id: operation.operationID.rawValue, owner: record.key.owner,
                                         operation: operation, scope: scope ?? self.scope, generations: generations ?? self.generations,
                                         deadline: deadline, mutations: [.upsert(record)])
        return .ownerChanges(plan)
    }

    func operationSnapshot() throws -> OperationSnapshot {
        let context = try FrozenContext(
            operationID: operation.operationID, scope: scope, configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations, deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_800_000_000)),
            interactionPolicy: .foreground
        )
        let version = OperationPlanVersion(revision: 1, digest: try SHA256Digest(bytes: Data(repeating: 0xA6, count: 32)))
        let plan = try OperationPlan(kind: .install, context: context, requestID: XCTUnwrap(operation.requestID),
                                     version: version, deadline: deadline)
        return try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
    }

    func cleanupProposal(view: ResourceRecoveryView, artifact: ArtifactRef, operation: OperationIdentity) throws -> ResourceCleanupProposal {
        let partition = try RecoveryPartition(family: .artifactFiles, scope: scope, storage: .files(rootID: UUID.zero))
        let fileOperation = operationFor(100)
        let resource = try RecoveryResource(partition: partition, reference: .file(try ProtectedFileReference(
            id: artifact.storageReferenceID, rootID: UUID.zero, owner: .artifacts, operation: fileOperation,
            scope: scope, generations: generations, digest: artifact.id.digest.digest,
            byteCount: artifact.byteCount, revision: 1
        )))
        let cleanupIdentity = try ResourceCleanupIdentity(resource: resource, operation: operation)
        let targets: [RecoveryInventoryTarget] = [
            .partitions, .owner(partition), .journal(partition), .outbox(partition), .storage(partition)
        ]
        let attestations = try Set(targets.map { target -> RecoveryInventoryAttestation in
            let query = try RecoveryInventoryQuery(view: view, target: target)
            return RecoveryInventoryAttestation(id: UUID(), query: query, inventoryRevision: view.revision.value,
                                                scannedCount: target == .partitions || target == .storage(partition) ? 1 : 0)
        })
        let candidate = try RecoveryStorageEntry(resource: resource, state: .staged, generation: .current, lease: .unleased)
        return try ResourceCleanupProposal(identity: cleanupIdentity, view: view, candidate: candidate, attestations: attestations)
    }
}

private func expectFailure<Result>(
    _ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
    _ work: () async throws -> Result
) async throws {
    do {
        _ = try await work()
        XCTFail("Expected \(code)", file: file, line: line)
    } catch let failure as Failure {
        XCTAssertEqual(failure.code, code, file: file, line: line)
    }
}

private enum ProbeFailure: Error {
    case timeout, lostResult, sqlite
}

private struct RecoveryVaultFixture: VaultSecretInputAccess {
    let authorization: VaultScope
    let input: SecretInput

    init(store: RecoveryStoreFixture) throws {
        let scope = try Scope(installationID: store.installationID, accountID: AccountID(store.id(141)))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        authorization = try VaultScope(owner: .accounts, operation: store.operation, scope: scope, generations: generations,
                                       allowedActions: [.store, .borrow, .release], allowedPurposes: [.accountCredential],
                                       deadline: store.deadline)
        input = SecretInput(id: store.id(142), issuer: .appPresentation, intendedConsumer: .accounts,
                            purpose: .accountCredential, operation: store.operation, scope: scope,
                            generations: generations, deadline: store.deadline)
    }

    func accountRecord(_ reference: SecretRef) throws -> AccountRecord {
        let account = AccountReference(accountID: try XCTUnwrap(authorization.scope.accountID),
                                       revision: AccountRecordRevision(rawValue: 1),
                                       generation: try XCTUnwrap(authorization.generations.account))
        let identity = try AppleAccountIdentityClaim(realmID: AppleRealmID(rawValue: "synthetic"), dsid: AppleDSID(rawValue: "42"))
        return try AccountRecord(reference: account, installationID: reference.scope.installationID,
                                 emailLocator: AccountEmailLocator(rawValue: "fixture@example.invalid"), displayName: nil,
                                 verifiedIdentity: VerifiedAppleAccountIdentity(claim: identity), status: .verified,
                                 selectedMembership: nil, credentialReference: reference)
    }

    func withSecretInput(
        _ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        try Data([42]).withUnsafeBytes { try body($0, VaultInputBinding(issuer: .appPresentation)) }
    }
}

private final class RecoveryVaultKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "synthetic-recovery-tests")
    private let lock = NSLock()
    private var metadata = [String: Data]()
    private var adds = 0
    var addCalls: Int { lock.withLock { adds } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            adds += 1
            guard self.metadata[account] == nil else { return .status(errSecDuplicateItem) }
            self.metadata[account] = metadata
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            guard let metadata = metadata[account] else { return .failure(errSecItemNotFound) }
            let attributes = ScopedVaultKeychainAttributes(
                itemClass: kSecClassGenericPassword as String, serviceIdentifier: policy.serviceIdentifier,
                account: account, accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                synchronizable: false, accessGroup: nil
            )
            return .success(ScopedVaultKeychainRecord(metadata: metadata, secret: includeSecret ? Data([42]) : nil, attributes: attributes))
        }
    }

    func delete(account: String) -> OSStatus { errSecItemNotFound }
}

private struct RecoveryFilesFixture: ProtectedFileSourceAccess {
    let root: URL
    let scope: FileScope
    let clock: RecoveryStoreClock
    let bytes = Data([1, 2, 3])
    let source: ArtifactRef

    init(store: RecoveryStoreFixture) throws {
        let temporaryPath = store.rootURL.standardizedFileURL.path
        let physicalPath = temporaryPath.hasPrefix("/var/") ? "/private" + temporaryPath : temporaryPath
        root = URL(fileURLWithPath: physicalPath, isDirectory: true).appendingPathComponent("file-fixture", isDirectory: true)
        scope = try FileScope(rootID: store.id(144), owner: .artifacts, operation: store.operation, scope: store.scope,
                              generations: store.generations, allowedActions: [.write, .read, .rename], deadline: store.deadline)
        clock = store.clock
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        source = try ArtifactRef(id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(rawValue: "ipa")),
                                 byteCount: UInt64(bytes.count), storageReferenceID: store.id(145))
    }

    func makeAdapter() -> ProtectedFileStore {
        ProtectedFileStore(rootURL: root, installationID: scope.scope.installationID, sourceAccess: self, clock: clock)
    }

    func stage(_ id: UUID, using adapter: ProtectedFileStore) async throws -> ProtectedFileReference {
        let stage = try ProtectedFileStage(id: id, source: .artifact(source), operation: scope.operation, scope: scope.scope,
                                          generations: scope.generations, digest: source.id.digest.digest,
                                          byteCount: source.byteCount, deadline: scope.deadline)
        let receipt = try await adapter.files(.stage(stage), authorization: scope)
        guard case .staged(let reference) = receipt.outcome else { throw ProbeFailure.lostResult }
        return reference
    }

    func candidateURL(id: UUID) throws -> URL {
        let directory = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let name = id.uuidString.lowercased() + ".candidate"
        return try XCTUnwrap(directory.compactMap { $0 as? URL }.first { $0.lastPathComponent == name })
    }

    func withProtectedFileSource(
        _ source: ProtectedFileSource, authorization: FileScope, using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        try bytes.withUnsafeBytes(body)
    }
}

private struct RecoveryStoreClock: MonotonicClock {
    let instant: MonotonicInstant
    func now() -> MonotonicInstant { instant }
}

private extension UUID {
    static let zero = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}
