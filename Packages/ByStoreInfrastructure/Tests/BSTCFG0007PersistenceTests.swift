import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0007PersistenceTests: XCTestCase {
    func testLegacyM13AliasesPersistCanonicallyAndRestoreWithoutChangingOtherSettings() async throws {
        let fixture = try M13ConfigurationPersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.scope)
        let defaults = try M13DeveloperToolsConfiguration(snapshot: empty, expectedScope: fixture.scope)
        XCTAssertEqual(empty.revision.rawValue, 0)
        XCTAssertFalse(defaults.serverPathPreferred)
        XCTAssertNil(defaults.serverAddress)

        let unrelatedID = try SettingID("SET-050")
        let context = try fixture.context(revision: empty.revision)
        let unrelatedDraft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: context,
            changes: [.set(
                SettingValue(string: "preserve-existing-value"),
                for: SettingIdentity(id: unrelatedID, scope: fixture.scope)
            )]
        )
        let seeded = try await repository.preview(unrelatedDraft, expectedRevision: empty.revision.rawValue)
        let seededSnapshot = try await repository.commit(seeded)
        XCTAssertEqual(seededSnapshot.setting(unrelatedID)?.value, try SettingValue(string: "preserve-existing-value"))

        let importedPlan = try await repository.importCandidate(fixture.artifact, scope: fixture.scope)
        let importPlan = try fixture.authorize(importedPlan)
        XCTAssertEqual(importPlan.validation.changes.map { $0.identity.id.rawValue }.sorted(), ["SET-005", "SET-006"])
        XCTAssertEqual(importPlan.validation.affectedOwners, [.jit])
        XCTAssertEqual(importPlan.validation.effects, [.invalidateGeneration])
        XCTAssertEqual(importPlan.validation.transitions, [.drain])

        let committed = try await repository.commit(importPlan)
        XCTAssertEqual(committed.revision.rawValue, seededSnapshot.revision.rawValue + 1)
        XCTAssertEqual(Set(committed.settings.map { $0.identity.id.rawValue }), ["SET-005", "SET-006", "SET-050"])
        XCTAssertEqual(committed.setting(try SettingID("SET-005"))?.businessOwner, .jit)
        XCTAssertEqual(committed.setting(try SettingID("SET-005"))?.identity.scope, fixture.scope)
        XCTAssertEqual(committed.setting(try SettingID("SET-005"))?.value, SettingValue(boolean: true))
        XCTAssertEqual(committed.setting(try SettingID("SET-006"))?.value, try SettingValue(string: "https://jit.example:8443"))
        XCTAssertEqual(committed.setting(unrelatedID)?.value, try SettingValue(string: "preserve-existing-value"))

        let projection = try M13DeveloperToolsConfiguration(snapshot: committed, expectedScope: fixture.scope)
        XCTAssertTrue(projection.serverPathPreferred)
        XCTAssertEqual(projection.serverAddress?.value, "https://jit.example:8443")

        try await store.close()
        let reopenedStore = fixture.makeStore()
        let reopenedRepository = fixture.makeRepository(store: reopenedStore)
        let restored = try await reopenedRepository.snapshot(fixture.scope)
        XCTAssertEqual(restored, committed)
        let restoredProjection = try M13DeveloperToolsConfiguration(snapshot: restored, expectedScope: fixture.scope)
        XCTAssertEqual(restoredProjection, projection)
        XCTAssertEqual(restored.setting(unrelatedID)?.value, try SettingValue(string: "preserve-existing-value"))
        try await reopenedStore.close()
    }

    func testFailedM13WriteRollsBackAndPreservesLastGoodConfiguration() async throws {
        let fixture = try M13ConfigurationPersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.scope)
        let unrelatedID = try SettingID("SET-050")
        let unrelatedDraft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: initial.id,
            context: fixture.context(revision: initial.revision),
            changes: [.set(
                SettingValue(string: "keep-after-failed-write"),
                for: SettingIdentity(id: unrelatedID, scope: fixture.scope)
            )]
        )
        let unrelatedPlan = try await repository.preview(unrelatedDraft, expectedRevision: initial.revision.rawValue)
        let lastGood = try await repository.commit(unrelatedPlan)
        let storeRevisionBeforeFailure = try await store.recoveryStoreRevision(schema: fixture.schema)
        let enabledID = try SettingID("SET-005")
        let addressID = try SettingID("SET-006")
        let m13Draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: lastGood.id,
            context: fixture.context(revision: lastGood.revision),
            changes: [
                .set(SettingValue(boolean: true), for: SettingIdentity(id: enabledID, scope: fixture.scope)),
                .set(SettingValue(string: "https://jit.example:8443"), for: SettingIdentity(id: addressID, scope: fixture.scope))
            ]
        )
        let uncommittedPlan = try await repository.preview(m13Draft, expectedRevision: lastGood.revision.rawValue)
        let authorizedPlan = try fixture.authorize(uncommittedPlan)

        await store.armFaultForTesting(.saveFailedBeforeCommit)
        do {
            _ = try await repository.commit(authorizedPlan)
            XCTFail("The injected pre-save failure must reject the M13 configuration write.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }

        let persisted = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(persisted, lastGood)
        XCTAssertEqual(persisted.revision, lastGood.revision)
        XCTAssertEqual(persisted.setting(unrelatedID)?.value, try SettingValue(string: "keep-after-failed-write"))
        XCTAssertEqual(persisted.setting(enabledID)?.value, SettingValue(boolean: false))
        XCTAssertNil(persisted.setting(addressID))
        let storeRevisionAfterFailure = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(storeRevisionAfterFailure, storeRevisionBeforeFailure)
        let projection = try M13DeveloperToolsConfiguration(snapshot: persisted, expectedScope: fixture.scope)
        XCTAssertFalse(projection.serverPathPreferred)
        XCTAssertNil(projection.serverAddress)
        try await store.close()
    }
}

private struct M13ConfigurationPersistenceFixture {
    let rootURL: URL
    let installationID: InstallationID
    let scope: SettingScope
    let generations: ContextGenerations
    let schema: StoreSchema
    let settingSchema: SettingSchema
    let clock = M13ConfigurationPersistenceClock()
    let artifact: ArtifactRef

    init() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTCFG0007-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: Self.uuid(1))
        scope = try SettingScope(
            installationID: installationID,
            accountID: AccountID(rawValue: Self.uuid(2))
        )
        generations = ContextGenerations(account: AccountGeneration(rawValue: 4))
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(3)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )

        var descriptors = try M13Settings.configurationDescriptors()
        let unrelated = try SettingDefinition(
            id: SettingID("SET-050"),
            valueKind: .string,
            defaultValue: .absent,
            businessOwner: .application,
            scopes: [.account],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        )
        descriptors.append(try SettingDescriptor(definition: unrelated))
        settingSchema = try SettingSchema(descriptors: descriptors)

        let digest = try SHA256Digest(bytes: Data(repeating: 0x5A, count: 32))
        artifact = try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(rawValue: "configuration")),
            byteCount: 32,
            storageReferenceID: Self.uuid(4)
        )
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
    }

    func makeRepository(store: PrivateStore) -> ConfigurationRepository {
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        let reader = M13AliasCandidateReader(
            artifact: artifact,
            store: store,
            storeSchema: schema,
            clock: clock
        )
        return ConfigurationRepository(
            store: store,
            schema: schema,
            settingSchema: settingSchema,
            currentGenerations: { requestedScope in
                guard requestedScope == self.scope else {
                    throw M13ConfigurationPersistenceFailure.unavailable
                }
                return try await fence.currentGenerations(for: requestedScope.identity)
            },
            clock: clock,
            generationFence: fence,
            artifactReader: reader,
            retentionAuthority: M13ConfigurationRetentionAuthority()
        )
    }

    func context(revision: ConfigurationRevision) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(5)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 120)),
            interactionPolicy: .foreground
        )
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let attempt = AttemptID(rawValue: plan.id)
        let now = clock.now()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(12)),
            operationID: plan.validation.context.operationID,
            attemptID: attempt,
            generations: generations,
            deadline: MonotonicDeadline(instant: try now.advanced(byNanoseconds: 10_000_000_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: attempt,
            generations: generations,
            choice: .approve
        )
        let validationContext = DecisionValidationContext(
            operationID: request.operationID,
            attemptID: attempt,
            generations: generations
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: validationContext,
            at: now,
            expiresAt: Date(timeIntervalSinceNow: 30)
        )
        return try plan.authorizing(authorization, at: Date())
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private struct M13ConfigurationPersistenceClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private enum M13ConfigurationPersistenceFailure: Error {
    case unavailable
}

private actor M13AliasCandidateReader: ConfigurationArtifactReader {
    private let artifact: ArtifactRef
    private let store: PrivateStore
    private let storeSchema: StoreSchema
    private let clock: any MonotonicClock

    init(artifact: ArtifactRef, store: PrivateStore, storeSchema: StoreSchema, clock: any MonotonicClock) {
        self.artifact = artifact
        self.store = store
        self.storeSchema = storeSchema
        self.clock = clock
    }

    func acquire(_ request: ConfigurationArtifactReadRequest) async throws -> ConfigurationArtifactLease {
        guard request.artifact == artifact else { throw M13ConfigurationPersistenceFailure.unavailable }
        let protectedFile = try ProtectedFileReference(
            id: M13ConfigurationPersistenceFixture.uuid(6),
            rootID: M13ConfigurationPersistenceFixture.uuid(7),
            owner: .artifacts,
            operation: request.operation,
            scope: request.scope.identity,
            generations: request.generations,
            digest: artifact.id.digest.digest,
            byteCount: artifact.byteCount,
            revision: 1
        )
        return try ConfigurationArtifactLease(
            id: M13ConfigurationPersistenceFixture.uuid(8),
            artifact: artifact,
            protectedFile: protectedFile,
            operation: request.operation,
            scope: request.scope,
            generations: request.generations,
            artifactRevision: 1,
            holderRevision: 1,
            deadline: request.deadline,
            issuedAt: clock.now()
        )
    }

    func readCandidate(_ lease: ConfigurationArtifactLease) async throws -> ConfigurationCandidate {
        let current = try await store.readLatestConfiguration(
            scope: lease.scope,
            generations: lease.generations,
            schema: storeSchema
        )
        let revision = current?.revision ?? ConfigurationRevision(rawValue: 0)
        let context = try FrozenContext(
            operationID: lease.operation.operationID,
            scope: lease.scope.identity,
            configurationRevision: revision,
            generations: lease.generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 90)),
            interactionPolicy: .foreground
        )
        return try ConfigurationCandidate(
            scope: lease.scope,
            baseSnapshotID: ConfigSnapshotID(
                scope: lease.scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: revision
            ),
            context: context,
            entries: [
                try SettingCandidateEntry(identifier: "isSideJITServerEnabled", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "textInputSideJITServerurl", value: .string("  https://jit.example:8443  "))
            ]
        )
    }

    func release(_ lease: ConfigurationArtifactLease) async throws {}
}

private actor M13ConfigurationRetentionAuthority: ConfigurationRetentionAuthority {
    func authorize(_ request: ConfigurationRetentionRequest) async throws -> ConfigurationRetentionApproval {
        try ConfigurationRetentionApproval(
            id: M13ConfigurationPersistenceFixture.uuid(9),
            request: request,
            authorityRegistrationID: M13ConfigurationPersistenceFixture.uuid(10),
            authorityInstanceID: M13ConfigurationPersistenceFixture.uuid(11),
            authorityRevision: 1,
            expiresAt: Date(timeIntervalSinceNow: 300)
        )
    }

    func abandon(_ approval: ConfigurationRetentionApproval) async throws {}
}
