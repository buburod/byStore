@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTOPS0002Tests: XCTestCase {
    func testInstallUpdateAndRemovalRetainExactOriginalsAcrossReopen() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        var store = try await f.open()
        var owner = try f.owner(store)
        let original = try await f.artifact(1, store: store)
        let first = try f.record(1, hold: original)
        let install = try await f.completion(.install, owner: owner)
        let installed = try f.observation(install, current: first)
        let firstReceipt = try await owner.commitOutcome(install, installedState: installed,
                                                         holds: [original], recovery: f.eventResources)
        let replay = try await owner.commitOutcome(install, installedState: installed,
                                                   holds: [original], recovery: f.eventResources)
        XCTAssertEqual(firstReceipt, replay)
        try await store.close()

        store = try await f.open()
        owner = try f.owner(store)
        let reopened = try await f.read(owner)
        XCTAssertEqual(reopened, first)
        let newer = try await f.artifact(2, store: store)
        let second = try f.record(2, hold: newer)
        let update = try await f.completion(.update, owner: owner)
        _ = try await owner.commitOutcome(update, installedState: f.observation(update, current: second, prior: first),
                                          holds: [newer, original], recovery: f.eventResources)
        let removal = try await f.completion(.remove, owner: owner)
        _ = try await owner.commitOutcome(removal, installedState: f.observation(removal, current: nil, prior: second),
                                          holds: [newer], recovery: f.eventResources)
        try await store.close()
        store = try await f.open()
        let removed = try await f.read(f.owner(store))
        XCTAssertEqual(removed?.installedApplicationID, first.installedApplicationID)
        XCTAssertEqual(removed?.activity, .tombstone)
        XCTAssertEqual(removed?.revision.rawValue, 3)
        XCTAssertEqual(removed?.artifactID, newer.artifactID)

        let page = try await f.artifacts(store).inventory(f.inventory(store))
        guard case .complete(let attestation) = page.end else { return XCTFail("Expected exact terminal coverage") }
        XCTAssertEqual(Int(attestation.scannedCount), page.entries.count)
        let retained = page.entries.filter { $0.holder == .appManagement }
        XCTAssertEqual(Set(retained.compactMap { entry -> UUID? in
            guard case .file(let file) = entry.resource.reference else { return nil }
            return file.id
        }), [original.file.id, newer.file.id])
        XCTAssertTrue(retained.allSatisfy {
            $0.source == .retained(.installedApplication(first.installedApplicationID)) && $0.committedRevision.scope == f.scope
        })

        let partition = try f.partition()
        let resource = try RecoveryResource(partition: partition, reference: .file(original.file))
        let holdResolution = try await RecoveryHoldResolutionRequest(owner: .artifacts, resource: resource,
            subject: .operation(removal.identityForTest), expectedStoreRevision: store.recoveryStoreRevision(schema: f.schema),
            resolutionAttemptID: UUID())
        await f.expect(.unavailable) {
            _ = try await f.artifacts(store).authorizeHoldResolution(holdResolution)
        }
        try await store.close()
    }

    func testOutboxFaultRollsBackInstalledRecordAndUnknownSaveReadsBackWithoutWriting() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let asset = try await f.artifact(3, store: store)
        let event = try await f.completion(.install, owner: owner)
        let state = try f.observation(event, current: f.record(1, hold: asset))
        let before = try await store.recoveryStoreRevision(schema: f.schema)
        await store.armFaultForTesting(.failAfterOutboxWrite)
        await f.expect(.persistenceFailure) {
            _ = try await owner.commitOutcome(event, installedState: state, holds: [asset], recovery: f.eventResources)
        }
        let absent = try await f.read(owner)
        let uncommitted = try await owner.reconcileOutcome(event, installedState: state, deadline: f.deadline)
        let rolledBack = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertNil(absent)
        XCTAssertNil(uncommitted)
        XCTAssertEqual(rolledBack, before)
        let precommit = try await f.artifacts(store).inventory(f.inventory(store))
        XCTAssertFalse(precommit.entries.contains { $0.holder == .appManagement })

        await store.armFaultForTesting(.unknownAfterSave)
        let acknowledgement = try await owner.commitOutcome(event, installedState: state, holds: [asset], recovery: f.eventResources)
        guard case .unknown = acknowledgement.outcome else { return XCTFail("Expected uncertain save acknowledgement") }
        let after = try await store.recoveryStoreRevision(schema: f.schema)
        let reconciled = try await owner.reconcileOutcome(event, installedState: state, deadline: f.deadline)
        let checked = try await store.recoveryStoreRevision(schema: f.schema)
        let committed = try await f.read(owner)
        XCTAssertEqual(reconciled?.outcome, .outcomeCommitted(event, installedState: state))
        XCTAssertEqual(committed, state.currentRecord)
        XCTAssertEqual(after.value, before.value + 1)
        XCTAssertEqual(checked, after)
        try await store.close()
    }

    func testSlotIsUniqueAcrossAccountAndTeamButIndependentAcrossDevices() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let first = try f.record(1)
        let event = try await f.completion(.install, owner: owner)
        _ = try await owner.commitOutcome(event, installedState: f.observation(event, current: first),
                                          holds: [], recovery: f.eventResources)

        let otherAccount = try Scope(installationID: f.scope.installationID, accountID: .init(UUID()),
            teamID: .init("PRIVATE-OTHER-TEAM"), deviceID: f.scope.deviceID, appID: f.scope.appID)
        try await f.fence.replace(f.generations, for: otherAccount)
        let takeover = try await f.completion(.install, owner: owner, in: otherAccount)
        let duplicate = try f.record(1, scope: otherAccount, id: .init(UUID()))
        await f.expect(.conflictingIdentity) {
            _ = try await owner.commitOutcome(takeover, installedState: f.observation(takeover, current: duplicate),
                                              holds: [], recovery: f.eventResources)
        }
        await f.expect(.staleGeneration) {
            _ = try await owner.record(f.installedID, scope: otherAccount, generations: f.generations, deadline: f.deadline)
        }

        let otherDevice = DeviceID(rawValue: UUID())
        let otherKey = InstalledApplicationKey(deviceID: otherDevice, effectiveBundleID: f.key.effectiveBundleID)
        let independent = try Scope(installationID: f.scope.installationID, accountID: f.scope.accountID,
            teamID: f.scope.teamID, deviceID: otherDevice, appID: .installed(otherKey))
        try await f.fence.replace(f.generations, for: independent)
        let second = try f.record(1, scope: independent, id: .init(UUID()))
        let install = try await f.completion(.install, owner: owner, in: independent)
        _ = try await owner.commitOutcome(install, installedState: f.observation(install, current: second),
                                          holds: [], recovery: f.eventResources)
        let unaffected = try await f.read(owner)
        let isolated = try await owner.record(second.installedApplicationID, scope: independent,
                                              generations: f.generations, deadline: f.deadline)
        XCTAssertEqual(unaffected, first)
        XCTAssertEqual(isolated, second)
        try await store.close()
    }

    func testWrongReadbackAndOrdinaryWriterCannotPublishAnInstalledSlot() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let record = try f.record(1)
        let event = try await f.completion(.install, owner: owner)
        let claim = try f.observation(event, current: record, evidence: .claim)
        await f.expect(.userRejected, privateValues: [f.key.effectiveBundleID.rawValue, record.version]) {
            _ = try await owner.commitOutcome(event, installedState: claim, holds: [], recovery: f.eventResources)
        }
        let valid = try f.observation(event, current: record)
        let journal = OperationJournalStore(store: store, schema: f.schema)
        await f.expect(.userRejected) {
            _ = try await journal.journal(.commitOutcome(event: event, installedState: valid), owner: .appManagement,
                                          recovery: f.eventResources)
        }
        let command = try OwnerMutationPlan(id: UUID(), owner: .appManagement,
            operation: event.identityForTest, scope: f.scope, generations: f.generations,
            deadline: f.deadline, mutations: [.upsert(.installedApplication(record))])
        await f.expect(.userRejected) {
            _ = try await store.commit(.ownerChanges(command), expectedRevision: store.revision(for: f.scope, generations: f.generations))
        }
        let after = try await f.read(owner)
        XCTAssertNil(after)
        XCTAssertFalse(String(reflecting: claim).contains(f.key.effectiveBundleID.rawValue))
        try await store.close()
    }

    func testProfileOnlyRefreshKeepsSignerAndOriginalWhileFullResignUsesExactReadback() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let asset = try await f.artifact(4, store: store)
        let first = try f.record(1, hold: asset, signing: 1, profileRevision: 1)
        let install = try await f.completion(.install, owner: owner)
        _ = try await owner.commitOutcome(install, installedState: f.observation(install, current: first),
                                          holds: [asset], recovery: f.eventResources)
        let refresh = try await f.completion(.profileRefresh, owner: owner)
        XCTAssertEqual(refresh.terminalSnapshot?.effects.map(\.intent.kind), [.profileMutation])
        let changedSigner = try f.record(2, hold: asset, signing: 2, profileRevision: 2)
        await f.expect(.userRejected) {
            _ = try await owner.commitOutcome(refresh,
                installedState: f.observation(refresh, current: changedSigner, prior: first),
                holds: [asset], recovery: f.eventResources)
        }
        let renewed = try f.record(2, hold: asset, signing: 1, profileRevision: 2)
        _ = try await owner.commitOutcome(refresh, installedState: f.observation(refresh, current: renewed, prior: first),
                                          holds: [asset], recovery: f.eventResources)
        let resign = try await f.completion(.fullResign, owner: owner)
        let resigned = try f.record(3, hold: asset, signing: 2, profileRevision: 3)
        _ = try await owner.commitOutcome(resign, installedState: f.observation(resign, current: resigned, prior: renewed),
                                          holds: [asset], recovery: f.eventResources)
        let last = try await f.read(owner)
        XCTAssertEqual(last?.signer, resigned.signer)
        XCTAssertEqual(last?.profileBindings, resigned.profileBindings)
        try await store.close()
    }

    func testPartialProfileObservationRetainsLastGoodAndRequiresReconciliation() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        var store = try await f.open()
        let owner = try f.owner(store)
        let first = try f.record(1)
        let install = try await f.completion(.install, owner: owner)
        _ = try await owner.commitOutcome(install, installedState: f.observation(install, current: first),
                                          holds: [], recovery: f.eventResources)
        let partial = try await f.submitted(.profileRefresh, owner: owner)
        let acknowledgement = f.acknowledgement(partial, certainty: .partial)
        let acknowledged = try await f.advance(partial, .effectAcknowledged(acknowledgement, attemptID: partial.attemptID), owner: owner)
        let recovery = try await f.advance(acknowledged, .transition(to: .recoveryRequired,
            evidence: .uncertainOutcome(.partialEffect)), owner: owner)
        try await store.close()
        store = try await f.open()
        let reopened = try f.owner(store)
        let read = try await reopened.persist(.read(recovery.operationID, scope: recovery.scope,
            generations: recovery.generations, after: .init(rawValue: 0)), recovery: f.readResources)
        XCTAssertEqual(read.outcome, .snapshot(recovery))
        XCTAssertEqual(recovery.recoveryReason, .partialEffect)
        XCTAssertTrue(recovery.hasUnresolvedEffects)
        let installed = try await f.read(reopened)
        XCTAssertEqual(installed, first)
        try await store.close()
    }

    func testLegacyRecordMigratesWithoutInventedHoldAndExactReadbackClosesCoverage() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        var store = try await f.open(version: PrivateStore.catalogWriterSchemaVersion)
        let legacySchema = try StoreSchema(id: f.schema.id, version: PrivateStore.catalogWriterSchemaVersion, minimumReadableVersion: 1)
        let asset = try await f.artifact(5, store: store, schema: legacySchema)
        let legacy = try f.record(1, hold: asset)
        let catalog = try CatalogRepository(store: store, schema: legacySchema, installationID: f.persistence.installation,
            artifacts: f.artifacts(store, schema: legacySchema), clock: f.clock)
        let catalogContext = CatalogRequestContext(operation: f.persistence.newOperation(), scope: f.persistence.scope,
            generations: ContextGenerations(), sourceGeneration: .init(rawValue: 1), deadline: f.deadline)
        let discovery = try await catalog.discoverySnapshot(for: f.persistence.scope, before: f.deadline)
        let feed = try SourceDiscoveryFeed(version: 1, recommended: [SourceDiscoveryEntry(identifier: "fixture")], blocked: [])
        _ = try await catalog.commitDiscovery(feed, replacing: discovery.revision,
                                              context: catalogContext, batchID: UUID())
        let expected = try await store.revision(for: f.scope, generations: f.generations)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .appManagement, operation: f.persistence.newOperation(),
            scope: f.scope, generations: f.generations, deadline: f.deadline, mutations: [.upsert(.installedApplication(legacy))])
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: expected)
        try await store.close()
        store = try await f.open()
        let owner = try f.owner(store)
        let migrated = try await f.read(owner)
        XCTAssertEqual(migrated, legacy)
        let restoredCatalog = try CatalogRepository(store: store, schema: f.schema, installationID: f.persistence.installation,
            artifacts: f.artifacts(store), clock: f.clock)
        let restoredDiscovery = try await restoredCatalog.discoverySnapshot(for: f.persistence.scope, before: f.deadline)
        XCTAssertEqual(restoredDiscovery.feed, feed)
        let unknown = try await f.artifacts(store).inventory(f.inventory(store))
        XCTAssertEqual(unknown.end, .incomplete(.unknownOwner))
        XCTAssertFalse(unknown.entries.contains { $0.holder == .appManagement })

        let update = try await f.completion(.update, owner: owner)
        let current = try f.record(2, hold: asset)
        _ = try await owner.commitOutcome(update, installedState: f.observation(update, current: current, prior: legacy),
                                          holds: [asset], recovery: f.eventResources)
        let proved = try await f.artifacts(store).inventory(f.inventory(store))
        guard case .complete = proved.end else { return XCTFail("Expected mapped current and history") }
        XCTAssertEqual(proved.entries.filter { $0.holder == .appManagement }.count, 1)
        try await store.close()
    }

    func testConsumerAcknowledgementRetainsHoldAndDoesNotInvalidateExactPagination() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let asset = try await f.artifact(0, store: store)
        let event = try await f.completion(.install, owner: owner)
        _ = try await owner.commitOutcome(event, installedState: f.observation(event, current: f.record(1, hold: asset)),
                                          holds: [asset], recovery: f.eventResources)
        let size = RecoveryInventoryPage<RecoveryOwnerReference>.capacity
        for index in 1..<size {
            _ = try await f.artifact(UInt8(index), store: store)
        }

        let journal = OperationJournalStore(store: store, schema: f.schema)
        let outbox = CommittedEventOutbox(journal: journal)
        var replay = CommittedEventReplayRequest(operationID: event.operationID, owner: .appManagement,
            scope: f.scope, generations: f.generations, after: .init(rawValue: 0))
        guard case .events(let page) = try await outbox.replay(replay) else { return XCTFail("Expected durable events") }
        for item in page.events {
            guard case .acknowledged(let cursor) = try await journal.acknowledgeConsumerEvent(
                item, request: replay, consumer: .notifications) else { return XCTFail("Expected acknowledgement") }
            replay = CommittedEventReplayRequest(operationID: replay.operationID, owner: .appManagement,
                scope: f.scope, generations: f.generations, after: cursor)
        }
        XCTAssertEqual(replay.after, event.committedRevision)
        let artifacts = f.artifacts(store)
        let request = try await f.inventory(store)
        let first = try await artifacts.inventory(request)
        XCTAssertEqual(first.entries.count, size)
        guard case .next(let continuation) = first.end else { return XCTFail("Expected exact continuation") }
        let repeatFirst = try await artifacts.inventory(request)
        XCTAssertEqual(repeatFirst, first)
        let next = try RecoveryInventoryRequest(query: request.query, after: continuation)
        let last = try await artifacts.inventory(next)
        guard case .complete(let terminal) = last.end else { return XCTFail("Expected terminal coverage") }
        XCTAssertEqual(terminal.scannedCount, UInt64(size + 1))
        let repeatLast = try await artifacts.inventory(next)
        XCTAssertEqual(last, repeatLast)
        let references = first.entries + last.entries
        XCTAssertEqual(references.filter { $0.holder == .appManagement }.count, 1)
        XCTAssertEqual(references.first(where: { $0.holder == .appManagement })?.resource.reference, .file(asset.file))
        let m08 = try await artifacts.historical(.artifactOwner(scope: asset.file.scope, generations: asset.file.generations,
            subject: asset.ownerKey), scope: asset.file.scope, generations: asset.file.generations, deadline: f.deadline)
        let expected = try await f.persistence.revision(store)
        await f.expect(.userRejected) {
            _ = try await artifacts.retire(.artifactOwner(scope: asset.file.scope, generations: asset.file.generations,
                subject: asset.ownerKey), operation: f.persistence.newOperation(), expected: expected,
                expectedRecordRevision: XCTUnwrap(m08).recordRevision, batchID: UUID(), deadline: f.deadline)
        }
        try await store.close()
    }

    func testTwoManifestRevisionsCanRetainTheSamePhysicalOriginal() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        var store = try await f.open()
        let operation = f.persistence.newOperation()
        let (original, file) = try await f.persistence.place(Data("synthetic original".utf8), operation: operation)
        let artifacts = f.artifacts(store)
        _ = try await artifacts.publish(ArtifactOwnershipRecord(subject: .acquired(original), file: file),
            operation: operation, expected: f.persistence.revision(store), batchID: UUID(), deadline: f.deadline)
        let first = try await f.inspection(of: original, file: file, version: 1, store: store)
        let second = try await f.inspection(of: original, file: file, version: 2, store: store)
        let owner = try f.owner(store)
        let installed = try f.record(1, hold: first)
        let install = try await f.completion(.install, owner: owner)
        _ = try await owner.commitOutcome(install, installedState: f.observation(install, current: installed),
                                          holds: [first], recovery: f.eventResources)
        let reinstalled = try f.record(2, hold: second)
        let update = try await f.completion(.reinstall, owner: owner)
        let state = try f.observation(update, current: reinstalled, prior: installed)
        let receipt = try await owner.commitOutcome(update, installedState: state, holds: [second, first], recovery: f.eventResources)
        let replay = try await owner.commitOutcome(update, installedState: state, holds: [first, second], recovery: f.eventResources)
        XCTAssertEqual(replay, receipt)
        try await store.close()
        store = try await f.open()
        let reopened = try await f.read(f.owner(store))
        XCTAssertEqual(reopened, reinstalled)
        let page = try await f.artifacts(store).inventory(f.inventory(store))
        guard case .complete = page.end else { return XCTFail("Expected complete shared-file coverage") }
        let appReferences = page.entries.filter { $0.holder == .appManagement }
        XCTAssertEqual(Set(appReferences.map(\.resource.reference)), [.file(file)])
        XCTAssertTrue(appReferences.contains { $0.source == .committed(.installedApplication(f.installedID)) })
        XCTAssertTrue(appReferences.contains { $0.source == .retained(.installedApplication(f.installedID)) })
        try await store.close()
    }

    func testSameLogicalSlotMovesToCurrentGenerationsOnlyAfterFreshReadback() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let first = try f.record(1)
        let install = try await f.completion(.install, owner: owner)
        _ = try await owner.commitOutcome(install, installedState: f.observation(install, current: first),
                                          holds: [], recovery: f.eventResources)
        let newGenerations = ContextGenerations(account: f.generations.account, team: f.generations.team,
                                                device: .init(rawValue: 2))
        try await f.fence.replace(newGenerations, for: f.scope)
        await f.expect(.staleGeneration) { _ = try await f.read(owner) }
        await f.expect(.staleGeneration) {
            _ = try await owner.record(f.installedID, scope: f.scope, generations: newGenerations, deadline: f.deadline)
        }
        await f.expect(.staleGeneration) {
            _ = try await owner.reconcileOutcome(install, installedState: f.observation(install, current: first), deadline: f.deadline)
        }
        let replacement = try f.record(2)
        let update = try await f.completion(.update, owner: owner)
        _ = try await owner.commitOutcome(update, installedState: f.observation(update, current: replacement, prior: first),
                                          holds: [], recovery: f.eventResources)
        let checked = try await owner.record(f.installedID, scope: f.scope, generations: newGenerations, deadline: f.deadline)
        XCTAssertEqual(checked, replacement)
        try await store.close()
    }

    func testStaleRevisionsMissingBindingsAndCancellationPreserveCurrentState() async throws {
        let f = try InstalledRepositoryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let asset = try await f.artifact(6, store: store)
        let event = try await f.completion(.install, owner: owner)
        let state = try f.observation(event, current: f.record(1, hold: asset))
        await f.expect(.unavailable) {
            _ = try await owner.commitOutcome(event, installedState: state, holds: [], recovery: f.eventResources)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await owner.commitOutcome(event, installedState: state, holds: [asset], recovery: f.eventResources)
        }
        await f.expect(.cancelled) { _ = try await cancelled.value }
        await f.expect(.deadlineExceeded) {
            _ = try await owner.record(f.installedID, scope: f.scope, generations: f.generations,
                                       deadline: .init(instant: f.clock.now()))
        }
        let empty = try await f.read(owner)
        XCTAssertNil(empty)
        _ = try await owner.commitOutcome(event, installedState: state, holds: [asset], recovery: f.eventResources)
        let next = try await f.completion(.update, owner: owner)
        await f.expect(.staleGeneration) {
            _ = try await owner.commitOutcome(next, installedState: f.observation(next, current: f.record(2, hold: asset)),
                                              holds: [asset], recovery: f.eventResources)
        }
        try await f.fence.replace(ContextGenerations(account: f.generations.account, team: f.generations.team,
                                                     device: .init(rawValue: 2)), for: f.scope)
        await f.expect(.staleGeneration) { _ = try await f.read(owner) }
        try await store.close()
    }
}

struct InstalledRepositoryFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let scope: Scope
    let schema: StoreSchema
    let key: InstalledApplicationKey
    let installedID = InstalledAppID(rawValue: UUID())
    let generations = ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 1))
    let fence: ConfigurationGenerationFenceCoordinator
    let eventResources: JournalRecoveryMetadata
    let readResources: JournalRecoveryMetadata
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    var clock: ArtifactRepositoryClock { persistence.clock }
    var deadline: MonotonicDeadline { persistence.deadline }

    init() throws {
        let persistence = try ArtifactRepositoryFixture()
        self.persistence = persistence
        let key = InstalledApplicationKey(deviceID: .init(rawValue: UUID()), effectiveBundleID: .init(rawValue: "example.private.slot"))
        self.key = key
        scope = try Scope(installationID: persistence.installation, accountID: .init(UUID()), teamID: .init("FIXTURETEAM"),
                          deviceID: key.deviceID, appID: .installed(key))
        schema = try StoreSchema(id: persistence.schemaID, version: PrivateStore.appManagementWriterSchemaVersion, minimumReadableVersion: 1)
        fence = ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: persistence.clock)
        eventResources = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
        readResources = try JournalRecoveryMetadata(operationResources: .unchanged)
    }

    func open(version: UInt32? = nil) async throws -> PrivateStore {
        try await persistence.open(version: version ?? schema.version)
    }

    func owner(_ store: PrivateStore) throws -> AppManagementRepository {
        try AppManagementRepository(store: store, schema: schema, installationID: persistence.installation,
                                    generations: fence, clock: clock)
    }

    func artifacts(_ store: PrivateStore, schema: StoreSchema? = nil) -> ArtifactsRepository {
        ArtifactsRepository(store: store, schema: schema ?? self.schema, files: persistence.files,
                            rootID: persistence.rootID, clock: clock)
    }

    func artifact(_ value: UInt8, store: PrivateStore, schema: StoreSchema? = nil) async throws -> InstalledArtifactHold {
        let operation = persistence.newOperation()
        let manifest = ManifestID(digest: try digest(value))
        let (artifact, file) = try await persistence.place(Data(repeating: value, count: 40), operation: operation, manifest: manifest)
        let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        _ = try await artifacts(store, schema: schema).publish(record, operation: operation, expected: persistence.revision(store),
                                                              batchID: UUID(), deadline: deadline)
        return InstalledArtifactHold(ownerKey: .acquired(artifact.id), artifactID: artifact.id, manifestID: manifest, file: file)
    }

    func inspection(of artifact: ArtifactRef, file: ProtectedFileReference, version: UInt8,
                    store: PrivateStore) async throws -> InstalledArtifactHold {
        let path = try BundleRelativePath(rawValue: "Payload/Private.app")
        let app = OriginalBundleID(rawValue: "example.private.original")
        let main = try ManifestTarget(path: path, kind: .mainApplication, originalBundleID: app,
            executablePath: .init(rawValue: "Payload/Private.app/Private"), executableDigest: digest(31),
            infoPlistDigest: digest(32), resources: [], byteCount: 12)
        let manifest = try BundleManifest(id: .init(digest: digest(41 + version)), artifactID: artifact.id,
            revision: UInt64(version), originalMainBundleID: app, targets: [main], platform: .init("ios"), expandedByteCount: 12)
        let record = try ArtifactOwnershipRecord(subject: .inspected(manifest, parent: artifact), file: file)
        _ = try await artifacts(store).publish(record, operation: persistence.newOperation(), expected: persistence.revision(store),
                                               batchID: UUID(), deadline: deadline)
        return InstalledArtifactHold(ownerKey: .manifest(manifest.id), artifactID: artifact.id, manifestID: manifest.id, file: file)
    }

    func read(_ owner: AppManagementRepository) async throws -> InstalledApplicationRecord? {
        try await owner.record(installedID, scope: scope, generations: generations, deadline: deadline)
    }

    func partition() throws -> RecoveryPartition {
        try RecoveryPartition(family: .artifactFiles, scope: persistence.scope, storage: .files(rootID: persistence.rootID))
    }

    func inventory(_ store: PrivateStore) async throws -> RecoveryInventoryRequest {
        let view = try await ResourceRecoveryView(id: UUID(), revision: store.recoveryStoreRevision(schema: schema), deadline: deadline)
        return try RecoveryInventoryRequest(query: .init(view: view, target: .owner(partition())))
    }

    func record(_ revision: UInt64, hold: InstalledArtifactHold? = nil, scope: Scope? = nil,
                id: InstalledAppID? = nil, signing: UInt8? = nil, profileRevision: UInt64? = nil,
                activity: InstalledApplicationActivity = .active) throws -> InstalledApplicationRecord {
        let scope = scope ?? self.scope
        guard case .installed(let key) = scope.appID else { throw CocoaError(.validationMissingMandatoryProperty) }
        let original = OriginalBundleID(rawValue: "example.private.original")
        let path = try BundleRelativePath(rawValue: "Payload/Private.app")
        var signer: InstalledSignerReference?
        var profiles: [InstalledProfileBinding] = []
        if let signing, let profileRevision {
            let team = AccountTeamKey(accountID: try XCTUnwrap(scope.accountID), appleTeamID: try XCTUnwrap(scope.teamID))
            let certificate = CertificateID(digest: try digest(signing))
            let identity = IdentityID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000000\(signing)")!)
            let keyIdentity = SigningIdentityKey(certificateID: certificate, keyID: .init(rawValue: identity.rawValue),
                                                publicKeyFingerprint: .init(digest: try digest(signing + 9)), accountTeam: team)
            signer = InstalledSignerReference(identityID: identity, signingKey: keyIdentity)
            let teamScope = try AccountTeamScope(scope: scope, generations: ContextGenerations(
                account: .init(rawValue: 1), session: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 1)))
            let target = try BundleTarget(path: path, kind: .application, originalBundleID: original,
                                          effectiveBundleID: key.effectiveBundleID, entitlements: ProvisioningEntitlements(entries: []))
            let selection = try IdentitySelection(identityID: identity, signingKey: keyIdentity, keyOwner: .team(team),
                keyGenerations: ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1)),
                policy: IdentityPolicy(use: .appleService, requiresTrustedIssuer: false,
                                       requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
            profiles = [try InstalledProfileBinding(scope: teamScope, application: key,
                device: PortalDeviceIdentifier(rawValue: "private-profile-test-device"), target: target,
                profileID: .init(digest: digest(20 + UInt8(profileRevision))), profileUUID: UUID(),
                identity: selection, certificateID: certificate, revision: .init(rawValue: profileRevision))]
        }
        return try InstalledApplicationRecord(installedApplicationID: id ?? installedID, key: key,
            revision: .init(rawValue: revision), scope: scope, mainBundlePath: path, originalMainBundleID: original,
            extensions: [], artifactID: hold?.artifactID, manifestID: hold?.manifestID, signer: signer,
            profileBindings: profiles, version: "PrivatePackageVersion", installedAt: date, activity: activity,
            evidence: .init(level: .independentlyObserved))
    }

    func digest(_ value: UInt8) throws -> SHA256Digest { try SHA256Digest(bytes: Data(repeating: value, count: 32)) }

    func observation(_ event: CommittedOperationEvent, current: InstalledApplicationRecord?,
                     prior: InstalledApplicationRecord? = nil, evidence: EvidenceLevel = .independentlyObserved) throws
        -> AppInstalledStateSnapshot {
        let terminal = try XCTUnwrap(event.terminalSnapshot)
        let selected = current?.key ?? prior?.key ?? key
        return try AppInstalledStateSnapshot(operationID: event.operationID, scope: terminal.scope,
            generations: terminal.generations, key: selected, presence: current == nil ? .absent : .present,
            currentRecord: current, lastKnownGoodRecord: prior, observedAt: date, evidence: .init(level: evidence))
    }

    func submitted(_ kind: OperationKind, owner: AppManagementRepository, in target: Scope? = nil) async throws -> OperationSnapshot {
        let operation = persistence.newOperation()
        let scope = target ?? self.scope
        let generations = try await fence.currentGenerations(for: scope)
        let context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: generations, deadline: .init(instant: date), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: kind, context: context, requestID: XCTUnwrap(operation.requestID),
                                    version: .init(revision: 1, digest: digest(81)), deadline: deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        _ = try await owner.persist(.admit(plan: plan, initialSnapshot: initial),
                                    recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let queued = try await advance(initial, .transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: clock.now()))), owner: owner)
        let running = try await advance(queued, .transition(to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                  currentGenerations: generations, at: clock.now()))), owner: owner)
        guard case .installed(let key) = scope.appID else { throw CocoaError(.fileReadCorruptFile) }
        let effectKind: OperationEffectKind = kind == .profileRefresh ? .profileMutation : (kind == .remove ? .deviceRemove : .deviceInstall)
        let intent = OperationEffectIntent(operationID: operation.operationID, effectID: .init(UUID()),
            attemptID: operation.attemptID, planVersion: plan.version, kind: effectKind,
            scope: scope, generations: generations, subjectIDs: [.installedApplication(key)],
            desiredDigest: try digest(82), deadline: deadline, requiresObservation: true)
        let intended = try await advance(running, .effectIntended(intent, at: clock.now()), owner: owner)
        return try await advance(intended, .effectSubmitted(effectID: intent.effectID, attemptID: intent.attemptID,
                                                           at: clock.now()), owner: owner)
    }

    func acknowledgement(_ snapshot: OperationSnapshot, certainty: EffectCertainty) -> EffectReceipt {
        let intent = snapshot.effects[0].intent
        return EffectReceipt(operationID: snapshot.operationID, effectID: intent.effectID, scope: intent.scope,
                             generations: intent.generations, subjectIDs: intent.subjectIDs, recordedAt: date,
                             certainty: certainty, evidence: .init(level: .serviceAcknowledged))
    }

    func completion(_ kind: OperationKind, owner: AppManagementRepository, in scope: Scope? = nil) async throws
        -> CommittedOperationEvent {
        let submitted = try await submitted(kind, owner: owner, in: scope)
        let acknowledged = try await advance(submitted, .effectAcknowledged(acknowledgement(submitted, certainty: .confirmed),
            attemptID: submitted.attemptID), owner: owner)
        let intent = acknowledged.effects[0].intent
        let observation = Observation(id: .init(UUID()), operationID: acknowledged.operationID, effectID: intent.effectID,
            scope: acknowledged.scope, generations: acknowledged.generations, subjectIDs: intent.subjectIDs, observedAt: date,
            evidence: .init(level: .independentlyObserved, expectedDigest: intent.desiredDigest, actualDigest: intent.desiredDigest))
        let observed = try await advance(acknowledged, .effectObserved(observation, attemptID: acknowledged.attemptID), owner: owner)
        let proof = try OperationCommitReceipt(operationID: observed.operationID, attemptID: observed.attemptID,
            planVersion: observed.plan.version, observedEffectIDs: [intent.effectID], outcomeDigest: digest(83), committedAt: date)
        let event = self.event(observed, .transition(to: .succeeded, evidence: .committed(proof, at: clock.now())))
        return try CommittedOperationEvent(before: observed, event: event, committedSnapshot: OperationReducer().reduce(observed, event))
    }

    func advance(_ before: OperationSnapshot, _ payload: OperationEventPayload, owner: AppManagementRepository) async throws
        -> OperationSnapshot {
        let event = self.event(before, payload)
        let snapshot = try OperationReducer().reduce(before, event)
        _ = try await owner.persist(.transition(before: before, event: event, committedSnapshot: snapshot), recovery: eventResources)
        return snapshot
    }

    func event(_ before: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
        OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision, payload: payload)
    }

    func expect(_ code: FailureCode, privateValues: [String] = [], file: StaticString = #filePath, line: UInt = #line,
                _ run: () async throws -> Void) async {
        do {
            try await run()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            for value in privateValues {
                XCTAssertFalse(String(describing: failure).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: failure).contains(value), file: file, line: line)
            }
        } catch {
            XCTFail("Unexpected untyped error \(error)", file: file, line: line)
        }
    }
}

private extension CommittedOperationEvent {
    var identityForTest: OperationIdentity {
        OperationIdentity(operationID: operationID, attemptID: attemptID)
    }
}
