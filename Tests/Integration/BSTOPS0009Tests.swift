@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0009Tests: XCTestCase {
    func testAuthenticatedAbsencePreservesCommittedSlotAndVersionAcrossStoreReopen() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.openStore()
        let owner = try f.owner(store)
        let record = try f.record()
        try await f.commitInstall(record, owner: owner)
        let before = try await store.recoveryStoreRevision(schema: f.schema)
        let flow = f.detector(read: owner.record, observe: { query, lease in
            XCTAssertEqual(query, try f.query())
            XCTAssertEqual(lease, f.lease)
            return try f.response(apps: [])
        })
        let detected = try await f.detect(flow)
        XCTAssertEqual(detected.presence, .absent)
        XCTAssertEqual(detected.retainedRecord, record)
        XCTAssertEqual(detected.readback?.scope, f.context.scope)
        XCTAssertEqual(detected.readback?.generations, f.context.generations)
        XCTAssertEqual(detected.readback?.operation, f.context.operation)
        XCTAssertEqual(detected.readback?.subjectIDs, [.device(f.key.deviceID)])
        let after = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(after, before)
        try await store.close()

        let reopened = try await f.openStore()
        let reopenedOwner = try f.owner(reopened)
        let restored = try await reopenedOwner.record(f.id, scope: f.context.scope, generations: f.context.generations,
                                                      deadline: f.context.deadline)
        XCTAssertEqual(restored, record)
        XCTAssertEqual(restored?.activity, .active)
        XCTAssertEqual(restored?.revision.rawValue, 1)
        try await reopened.close()
    }

    func testExactPresentReadbackKeepsObservedVersionSeparateFromRetainedMetadata() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let record = try f.record()
        let observed = try f.application()
        let flow = f.detector(read: { _, _, _, _ in record }, observe: { query, lease in
            XCTAssertEqual(query, try f.query())
            XCTAssertEqual(lease, f.lease)
            return try f.response(apps: [observed])
        })
        let result = try await f.detect(flow)
        XCTAssertEqual(result.presence, .present)
        XCTAssertEqual(result.retainedRecord, record)
        XCTAssertEqual(result.readback?.value, .installedApplications([observed]))
        XCTAssertNotEqual(observed.version, record.version)
        XCTAssertNotEqual(f.key.effectiveBundleID.rawValue, record.originalMainBundleID.rawValue)
        f.assertRedacted(result)
        f.assertRedacted(try XCTUnwrap(result.readback))
    }

    func testUntrackedAndTombstonedSlotsDoNotQueryAndOfflineRecordIsOnlyRetained() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let tombstone = try f.record(activity: .tombstone)
        let offline = try f.record()
        for row in [nil, tombstone, offline] {
            let flow = f.detector(read: { _, _, _, _ in row }, current: { _ in
                XCTFail("No current lease should be resolved for a metadata-only result.")
                return f.lease
            }, observe: { _, _ in
                XCTFail("No device query should be issued.")
                return try f.response(apps: [])
            })
            let result = try await flow.detect(f.id, context: f.context, lease: row == offline ? nil : f.lease)
            XCTAssertEqual(result.presence, .unknown)
            XCTAssertEqual(result.retainedRecord, row == offline ? offline : nil)
            XCTAssertNil(result.readback)
        }
    }

    func testForeignRecordsAndLeasesFailBeforeDeviceQuery() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let differentID = try f.record(id: .init(UUID()))
        let differentTeam = try Scope(installationID: f.context.scope.installationID, accountID: f.context.scope.accountID,
            teamID: .init("PRIVATE-DIFFERENT-TEAM"), deviceID: f.key.deviceID, appID: .installed(f.key))
        let wrongTeam = try f.record(scope: differentTeam)
        for row in [differentID, wrongTeam] {
            let flow = f.detector(read: { _, _, _, _ in row }, observe: { _, _ in
                XCTFail("Foreign metadata cannot authorize a query.")
                return try f.response(apps: [])
            })
            await f.expect(.staleGeneration) { _ = try await f.detect(flow) }
        }

        let record = try f.record()
        let flow = f.detector(read: { _, _, _, _ in record }, observe: { _, _ in
            XCTFail("The other device lease cannot be used.")
            return try f.response(apps: [])
        })
        let device = DeviceID(UUID())
        let elsewhere = InstalledApplicationKey(deviceID: device, effectiveBundleID: f.key.effectiveBundleID)
        let otherScope = try Scope(installationID: f.context.scope.installationID, accountID: f.context.scope.accountID,
            teamID: f.context.scope.teamID, deviceID: device, appID: .installed(elsewhere))
        let otherContext = DeviceRequestContext(operation: f.context.operation, scope: otherScope,
                                               generations: f.context.generations, deadline: f.context.deadline)
        let foreign = try f.makeLease(for: otherContext)
        await f.expect(.staleGeneration) {
            _ = try await flow.detect(f.id, context: f.context, lease: foreign)
        }
    }

    func testMalformedUnrelatedAndClaimedRowsCannotConfirmAnInstallationOrAbsence() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let record = try f.record()
        let unrelated = InstalledApplicationKey(deviceID: f.key.deviceID,
                                                effectiveBundleID: .init(rawValue: "example.private.unrelated"))
        let extra = try f.application(key: unrelated)
        let unverifiable = try f.application(evidence: .claim)
        let cases: [(DeviceObservation, FailureCode)] = [
            (try f.response(apps: [extra]), .invalidInput),
            (try f.response(apps: [unverifiable]), .integrityFailure),
            (try f.response(apps: [], level: .serviceAcknowledged), .integrityFailure),
            (try f.response(apps: [], subjects: [.device(f.key.deviceID), .installedApplication(f.key)]), .integrityFailure),
        ]
        for (observation, error) in cases {
            let flow = f.detector(read: { _, _, _, _ in record }, observe: { _, _ in observation })
            await f.expect(error) { _ = try await f.detect(flow) }
        }
    }

    func testOtherAttemptCannotConfirmTheSameDeviceAndBundle() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let record = try f.record()
        let otherAttempt = OperationIdentity(operationID: f.context.operation.operationID, attemptID: .init(UUID()),
                                             requestID: f.context.operation.requestID)
        let observation = try f.response(apps: [f.application()], operation: otherAttempt)
        let flow = f.detector(read: { _, _, _, _ in record }, observe: { _, _ in observation })
        await f.expect(.staleGeneration) { _ = try await f.detect(flow) }
    }

    func testPastAndFutureReadbackCannotBeUsedForTheCurrentQuery() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let record = try f.record()
        for time in [MonotonicInstant(uptimeNanoseconds: 9), MonotonicInstant(uptimeNanoseconds: 11)] {
            let response = try f.response(apps: [], at: time)
            let flow = f.detector(read: { _, _, _, _ in record }, observe: { _, _ in response })
            await f.expect(.staleGeneration) { _ = try await f.detect(flow) }
        }
    }

    func testChangedRevisionDuringReadbackPreventsPublication() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let initial = try f.record()
        let replacement = try f.record(revision: 2)
        let source = DetectionState(record: initial, lease: f.lease)
        let flow = f.detector(read: { _, _, _, _ in await source.record }, observe: { _, _ in
            await source.update(record: replacement)
            return try f.response(apps: [])
        })
        await f.expect(.staleGeneration) { _ = try await f.detect(flow) }
        let retained = await source.record
        XCTAssertEqual(retained, replacement)
    }

    func testServiceReplacementDuringReadbackInvalidatesSameScopeReply() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let record = try f.record()
        let replacement = try f.makeLease(for: f.context, serviceGeneration: 5)
        let source = DetectionState(record: record, lease: f.lease)
        let flow = f.detector(read: { _, _, _, _ in await source.record }, current: { _ in await source.lease },
                              observe: { _, _ in
            await source.update(lease: replacement)
            return try f.response(apps: [f.application()])
        })
        await f.expect(.staleGeneration) { _ = try await f.detect(flow) }
        let retained = await source.record
        XCTAssertEqual(retained, record)
    }

    func testCancellationAndDeadlineAfterAwaitDiscardReadback() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let record = try f.record()
        let before = f.detector(read: { _, _, _, _ in
            XCTFail("Cancelled work cannot read the repository.")
            return record
        }, observe: { _, _ in try f.response(apps: []) })
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await f.detect(before)
        }
        await f.expect(.cancelled) { _ = try await cancelled.value }

        let during = f.detector(read: { _, _, _, _ in record }, observe: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return try f.response(apps: [])
        })
        let pending = Task { try await f.detect(during) }
        await f.expect(.cancelled) { _ = try await pending.value }

        let expired = f.detector(read: { _, _, _, _ in record }, observe: { _, _ in
            f.clock.advance(to: f.context.deadline.instant)
            return try f.response(apps: [])
        })
        await f.expect(.deadlineExceeded) { _ = try await f.detect(expired) }
    }

    func testPartialAndStorageFailuresPreserveTypedFindingAndDoNotInventAbsence() async throws {
        let f = try DetectionFixture()
        defer { f.persistence.cleanup() }
        let record = try f.record()
        let partial = f.failure(.unavailable, certainty: .partial)
        let flow = f.detector(read: { _, _, _, _ in record }, observe: { _, _ in
            try DeviceObservation(result: .unavailable(partial), observedSubjects: [], backendCode: nil, evidence: .unavailable)
        })
        await f.expect(.unavailable, certainty: .partial) { _ = try await f.detect(flow) }
        let broken = f.detector(read: { _, _, _, _ in throw f.failure(.persistenceFailure) }, observe: { _, _ in
            XCTFail("Repository failure cannot authorize a device query.")
            return try f.response(apps: [])
        })
        await f.expect(.persistenceFailure) { _ = try await f.detect(broken) }
    }
}

private struct DetectionFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let id = InstalledAppID(UUID())
    let key: InstalledApplicationKey
    let context: DeviceRequestContext
    let schema: StoreSchema
    let fence: ConfigurationGenerationFenceCoordinator
    let lease: DeviceLease
    let clock = DetectionClock()
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let digest: SHA256Digest

    init() throws {
        let base = try ArtifactRepositoryFixture()
        persistence = base
        key = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init(rawValue: "example.private.detection"))
        let scope = try Scope(installationID: base.installation, accountID: .init(UUID()),
                              teamID: .init("PRIVATE-DETECTION-TEAM"), deviceID: key.deviceID, appID: .installed(key))
        let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 1), team: .init(rawValue: 1),
                                             device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        context = DeviceRequestContext(operation: base.newOperation(), scope: scope, generations: generations,
                                       deadline: .init(instant: .init(uptimeNanoseconds: 1_000)))
        schema = try StoreSchema(id: base.schemaID, version: PrivateStore.appManagementWriterSchemaVersion, minimumReadableVersion: 1)
        fence = ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: clock)
        digest = try SHA256Digest(bytes: Data(repeating: 0x31, count: 32))
        lease = try Self.lease(context, digest: digest, generation: 4, now: clock.now())
    }

    func makeLease(for context: DeviceRequestContext, serviceGeneration: UInt64 = 4) throws -> DeviceLease {
        try Self.lease(context, digest: digest, generation: serviceGeneration, now: clock.now())
    }

    private static func lease(_ context: DeviceRequestContext, digest: SHA256Digest,
                              generation: UInt64, now: MonotonicInstant) throws -> DeviceLease {
        let device = try XCTUnwrap(context.scope.deviceID)
        let service = DeviceServiceID("com.apple.mobile.installation_proxy")
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "synthetic-detection"),
            artifactDigest: digest, osBuild: "fixture-build", deviceFamily: "fixture-device", protocolKind: .lockdown,
            route: .usb, service: service, featureVariant: "readback")
        let request = try CapabilityRequest(target: device, capability: .installedAppQuery, key: key, context: context)
        let selected = try CapabilitySnapshot(target: device, capability: .installedAppQuery, key: key,
            status: .qualified(.init(rawValue: UUID())), generations: context.generations, observedAt: now,
            expiresAt: context.deadline.instant)
        return try DeviceLease(id: UUID(), request: request, capability: selected,
            serviceGeneration: .init(serviceID: service, generation: .init(rawValue: generation)),
            expiresAt: context.deadline.instant, now: now)
    }

    func detector(read: @escaping InstalledAppDetection.ReadRecord, current: InstalledAppDetection.CurrentLease? = nil,
                  observe: @escaping InstalledAppDetection.Observe) -> InstalledAppDetection {
        InstalledAppDetection(clock: clock, readRecord: read, currentLease: current ?? { _ in lease }, observe: observe)
    }

    func detect(_ flow: InstalledAppDetection) async throws -> InstalledAppDetection.Result {
        try await flow.detect(id, context: context, lease: lease)
    }

    func record(id: InstalledAppID? = nil, scope: Scope? = nil, revision: UInt64 = 1,
                activity: InstalledApplicationActivity = .active) throws -> InstalledApplicationRecord {
        try InstalledApplicationRecord(installedApplicationID: id ?? self.id, key: key, revision: .init(rawValue: revision),
            scope: scope ?? context.scope, mainBundlePath: .init(rawValue: "Payload/Private.app"),
            originalMainBundleID: .init(rawValue: "example.private.original"), extensions: [], profileBindings: [],
            version: "PrivateRetainedVersion", build: "30", installedAt: date, activity: activity,
            evidence: .init(level: .independentlyObserved))
    }

    func application(key: InstalledApplicationKey? = nil, evidence: EvidenceLevel = .independentlyObserved) throws
        -> InstalledApplicationSnapshot {
        try InstalledApplicationSnapshot(key: key ?? self.key, version: "PrivateObservedVersion",
            build: "31", evidence: .init(level: evidence))
    }

    func query() throws -> DeviceQuery { .installedApplications(try InstalledApplicationsQuery(keys: [key])) }

    func response(
        apps: [InstalledApplicationSnapshot], level: EvidenceLevel = .independentlyObserved,
        subjects: [EvidenceSubjectID]? = nil, at: MonotonicInstant? = nil, operation: OperationIdentity? = nil
    ) throws -> DeviceObservation {
        let subjects = subjects ?? ([.device(key.deviceID)] + apps.map { .installedApplication($0.key) })
        let readback = try DeviceQueryObservation(id: .init(UUID()), operation: operation ?? context.operation, scope: context.scope,
            generations: context.generations, observedAt: at ?? clock.now(), subjectIDs: subjects,
            value: .installedApplications(apps), evidence: .init(level: level))
        return try DeviceObservation(result: .query(readback), observedSubjects: subjects, backendCode: nil, evidence: .readBackVerified)
    }

    func openStore() async throws -> PrivateStore {
        let store = PrivateStore(rootURL: persistence.root, installationID: persistence.installation, clock: clock,
                                 journalWallTime: { date })
        switch try await store.open(schema) {
        case .ready: return store
        case .locked(let failure), .unavailable(let failure), .corrupt(let failure): throw failure
        case .unsupportedSchema, .migrationRequired: throw CocoaError(.fileReadCorruptFile)
        }
    }

    func owner(_ store: PrivateStore) throws -> AppManagementRepository {
        try AppManagementRepository(store: store, schema: schema, installationID: persistence.installation,
                                    generations: fence, clock: clock)
    }

    func commitInstall(_ record: InstalledApplicationRecord, owner: AppManagementRepository) async throws {
        let identity = persistence.newOperation()
        let selection = try FrozenContext(operationID: identity.operationID, scope: context.scope,
            configurationRevision: .init(rawValue: 1), generations: context.generations,
            deadline: .init(instant: date.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .install, context: selection, requestID: XCTUnwrap(identity.requestID),
                                    version: .init(revision: 1, digest: digest), deadline: context.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: identity.attemptID)
        _ = try await owner.persist(.admit(plan: plan, initialSnapshot: initial),
                                    recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let metadata = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
        var snapshot = initial
        func advance(_ payload: OperationEventPayload) async throws {
            let event = OperationEvent(operationID: identity.operationID, attemptID: identity.attemptID,
                                       expectedRevision: snapshot.revision, payload: payload)
            let next = try OperationReducer().reduce(snapshot, event)
            _ = try await owner.persist(.transition(before: snapshot, event: event, committedSnapshot: next), recovery: metadata)
            snapshot = next
        }
        try await advance(.transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: clock.now()))))
        try await advance(.transition(to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                  currentGenerations: context.generations, at: clock.now()))))
        let subjects: [EvidenceSubjectID] = [.installedApplication(key)]
        let intent = OperationEffectIntent(operationID: identity.operationID, effectID: .init(UUID()), attemptID: identity.attemptID,
            planVersion: plan.version, kind: .deviceInstall, scope: context.scope, generations: context.generations,
            subjectIDs: subjects, desiredDigest: digest, deadline: context.deadline, requiresObservation: true)
        try await advance(.effectIntended(intent, at: clock.now()))
        try await advance(.effectSubmitted(effectID: intent.effectID, attemptID: identity.attemptID, at: clock.now()))
        let confirmed = Observation(id: .init(UUID()), operationID: identity.operationID, effectID: intent.effectID,
            scope: context.scope, generations: context.generations, subjectIDs: subjects, observedAt: date,
            evidence: .init(level: .independentlyObserved, expectedDigest: digest, actualDigest: digest))
        try await advance(.effectObserved(confirmed, attemptID: identity.attemptID))
        let proof = OperationCommitReceipt(operationID: identity.operationID, attemptID: identity.attemptID, planVersion: plan.version,
            observedEffectIDs: [intent.effectID], outcomeDigest: digest, committedAt: date)
        let event = OperationEvent(operationID: identity.operationID, attemptID: identity.attemptID, expectedRevision: snapshot.revision,
                                   payload: .transition(to: .succeeded, evidence: .committed(proof, at: clock.now())))
        let terminal = try OperationReducer().reduce(snapshot, event)
        let envelope = try CommittedOperationEvent(before: snapshot, event: event, committedSnapshot: terminal)
        let state = try AppInstalledStateSnapshot(operationID: identity.operationID, scope: context.scope,
            generations: context.generations, key: key, presence: .present, currentRecord: record, lastKnownGoodRecord: nil,
            observedAt: date, evidence: .init(level: .independentlyObserved))
        _ = try await owner.commitOutcome(envelope, installedState: state, holds: [], recovery: metadata)
    }

    func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing, retry: .never,
            effectCertainty: certainty, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }

    func expect(_ code: FailureCode, certainty: EffectCertainty? = nil,
                file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let certainty { XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line) }
            assertRedacted(failure, file: file, line: line)
        } catch {
            XCTFail("Expected typed failure, got \(error)", file: file, line: line)
        }
    }

    func assertRedacted(_ value: Any, file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for sentinel in ["PRIVATE-DETECTION-TEAM", key.effectiveBundleID.rawValue, "PrivateObservedVersion",
                             "PrivateRetainedVersion", context.scope.installationID.rawValue.uuidString] {
                XCTAssertFalse(text.contains(sentinel), file: file, line: line)
            }
        }
    }
}

private final class DetectionClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { current } }
    func advance(to next: MonotonicInstant) { lock.withLock { current = next } }
}

private actor DetectionState {
    private(set) var record: InstalledApplicationRecord
    private(set) var lease: DeviceLease

    init(record: InstalledApplicationRecord, lease: DeviceLease) {
        self.record = record
        self.lease = lease
    }

    func update(record: InstalledApplicationRecord) { self.record = record }
    func update(lease: DeviceLease) { self.lease = lease }
}
