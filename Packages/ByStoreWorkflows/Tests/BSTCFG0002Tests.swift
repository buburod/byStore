import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreWorkflows

final class BSTCFG0002Tests: XCTestCase {
    func testConfigurationPortCommitRemainsPersistenceOnlyAndPreviewIsReadOnly() async throws {
        let fixture = try ConfigurationFixture()
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let preview = try await service.preview(fixture.draft, expectedRevision: fixture.current.revision.rawValue)
        XCTAssertEqual(preview.id, fixture.plan.id)
        let snapshotAfterPreview = try await service.snapshot(fixture.scope)
        let eventsAfterPreview = await owner.events()
        XCTAssertEqual(snapshotAfterPreview.id, fixture.current.id)
        XCTAssertTrue(eventsAfterPreview.isEmpty)

        let saved = try await service.commit(preview)
        XCTAssertEqual(saved.id, fixture.plan.proposedSnapshotID)
        let eventsAfterCommit = await owner.events()
        XCTAssertTrue(eventsAfterCommit.isEmpty, "ConfigurationPort.commit must only persist.")
    }

    func testImportCandidateDelegatesToTheRepositoryWithoutCommittingOrApplying() async throws {
        let fixture = try ConfigurationFixture()
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )
        let digest = ArtifactContentDigest(
            digest: try SHA256Digest(bytes: Data(repeating: 9, count: 32))
        )
        let artifact = try ArtifactRef(
            id: ArtifactID(digest: digest, kind: ArtifactKindID(rawValue: "configuration")),
            byteCount: 1,
            storageReferenceID: ConfigurationFixture.uuid(9)
        )

        let importedPlan = try await service.importCandidate(artifact, scope: fixture.scope)

        XCTAssertEqual(importedPlan.id, fixture.plan.id)
        let commitCount = await repository.commitCount()
        let ownerEvents = await owner.events()
        XCTAssertEqual(commitCount, 0)
        XCTAssertTrue(ownerEvents.isEmpty)
    }

    func testOwnerTransitionRequestRejectsWrongRevisionAndDuplicateSettings() throws {
        let fixture = try ConfigurationFixture()
        let validation = fixture.plan.validation
        let request = try ConfigurationOwnerChangeRequest(
            idempotencyKey: fixture.plan.id,
            owner: .accounts,
            scope: fixture.scope,
            baseSnapshotID: fixture.plan.baseSnapshotID,
            targetSnapshotID: fixture.plan.proposedSnapshotID,
            context: validation.context,
            changes: validation.changes,
            effects: validation.effects,
            transitions: validation.transitions
        )
        XCTAssertEqual(request.idempotencyKey, fixture.plan.id)
        XCTAssertEqual(request.context.generations, fixture.generations)

        XCTAssertThrowsError(try ConfigurationOwnerChangeRequest(
            idempotencyKey: fixture.plan.id,
            owner: .accounts,
            scope: fixture.scope,
            baseSnapshotID: fixture.plan.baseSnapshotID,
            targetSnapshotID: fixture.current.id,
            context: validation.context,
            changes: validation.changes,
            effects: validation.effects,
            transitions: validation.transitions
        ))
        XCTAssertThrowsError(try ConfigurationOwnerChangeRequest(
            idempotencyKey: fixture.plan.id,
            owner: .accounts,
            scope: fixture.scope,
            baseSnapshotID: fixture.plan.baseSnapshotID,
            targetSnapshotID: fixture.plan.proposedSnapshotID,
            context: validation.context,
            changes: validation.changes + validation.changes,
            effects: validation.effects,
            transitions: validation.transitions
        ))
    }

    func testCancelledPreviewLeavesSavedConfigurationAndOwnerStateUntouched() async throws {
        let fixture = try ConfigurationFixture()
        let barrier = AsyncBarrier()
        let repository = TestConfigurationRepository(fixture: fixture, previewBarrier: barrier)
        let owner = RecordingConfigurationOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let preview = Task {
            try await service.preview(fixture.draft, expectedRevision: fixture.current.revision.rawValue)
        }
        await barrier.waitUntilEntered()
        preview.cancel()
        await barrier.release()
        do {
            _ = try await preview.value
            XCTFail("A cancelled preview should not return an accepted plan.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, FailureCode.cancelled)
        }
        let stored = try await service.snapshot(fixture.scope)
        let events = await owner.events()
        XCTAssertEqual(stored.id, fixture.current.id)
        XCTAssertTrue(events.isEmpty)
    }

    func testApplyDrainsThenAppliesRestartsAndRequiresExactActiveReprobe() async throws {
        let fixture = try ConfigurationFixture(effect: .ownerManaged, transition: .drainRestartReprobe)
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)

        XCTAssertEqual(result.savedSnapshot.id, fixture.plan.proposedSnapshotID)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.active)
        XCTAssertEqual(result.activeRevision, fixture.plan.proposedSnapshotID.revision)
        let events = await owner.events()
        let optionalRequest = await owner.lastRequest()
        XCTAssertEqual(events, [.drain, .apply, .restart, .reprobe])
        let request = try XCTUnwrap(optionalRequest)
        XCTAssertEqual(request.idempotencyKey, fixture.plan.id)
        XCTAssertEqual(request.baseSnapshotID, fixture.current.id)
        XCTAssertEqual(request.targetSnapshotID, fixture.plan.proposedSnapshotID)
        XCTAssertEqual(request.context.generations, fixture.generations)
        XCTAssertEqual(request.changes, fixture.plan.validation.changes)
    }

    func testM13GenerationInvalidationDrainsAndAppliesWithoutRestartOrReprobe() async throws {
        let fixture = try ConfigurationFixture(
            effect: .invalidateGeneration,
            transition: .drain,
            owner: .jit,
            settingID: "SET-005",
            requiresExplicitAuthorization: true
        )
        let plan = try fixture.authorizedPlan()
        let repository = TestConfigurationRepository(fixture: fixture, plan: plan)
        let owner = RecordingConfigurationOwner(
            observation: try activeObservation(for: plan, scope: fixture.scope),
            label: "M13"
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .jit, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(plan)

        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.effectsPending)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.lastCompletedStep, .apply)
        let events = await owner.events()
        let optionalRequest = await owner.lastRequest()
        let request = try XCTUnwrap(optionalRequest)
        XCTAssertEqual(events, [.drain, .apply])
        XCTAssertEqual(request.owner, .jit)
        XCTAssertEqual(request.changes.map { $0.identity.id.rawValue }, ["SET-005"])
        XCTAssertEqual(request.effects, [.invalidateGeneration])
        XCTAssertEqual(request.transitions, [.drain])
    }

    func testRejectedM13PlanDoesNotDispatchGenerationInvalidation() async throws {
        let fixture = try ConfigurationFixture(
            effect: .invalidateGeneration,
            transition: .drain,
            owner: .jit,
            settingID: "SET-005",
            requiresExplicitAuthorization: true
        )
        let plan = try fixture.authorizedPlan()
        let advancedID = ConfigSnapshotID(
            scope: fixture.scope.identity,
            schemaVersion: fixture.current.id.schemaVersion,
            revision: ConfigurationRevision(rawValue: fixture.current.revision.rawValue + 1)
        )
        let advancedSnapshot = try ConfigSnapshot(
            id: advancedID,
            scope: fixture.scope,
            settings: fixture.current.settings,
            compatibilityEntries: fixture.current.compatibilityEntries
        )
        let repository = TestConfigurationRepository(fixture: fixture, current: advancedSnapshot, plan: plan)
        let owner = RecordingConfigurationOwner(
            observation: try activeObservation(for: plan, scope: fixture.scope),
            label: "M13"
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .jit, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        do {
            _ = try await service.apply(plan)
            XCTFail("A stale M13 setting plan must not dispatch generation invalidation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }

        let ownerEvents = await owner.events()
        let performedEffects = await owner.performedEffectCount()
        let commitAttempts = await repository.commitCount()
        let storedSnapshot = try await repository.snapshot(fixture.scope)
        XCTAssertTrue(ownerEvents.isEmpty)
        XCTAssertEqual(performedEffects, 0)
        XCTAssertEqual(commitAttempts, 1)
        XCTAssertEqual(storedSnapshot, advancedSnapshot)
    }

    func testEveryOwnerDrainsBeforeAnyOwnerAppliesOrRestarts() async throws {
        let fixture = try ConfigurationFixture(effect: .ownerManaged, transition: .drainRestartReprobe)
        let secondaryID = try SettingID("SET-051")
        let secondaryDefinition = try SettingDefinition(
            id: secondaryID,
            valueKind: .boolean,
            defaultValue: .value(SettingValue(boolean: false)),
            businessOwner: .anisette,
            scopes: [.account],
            migration: .versionedRevalidation,
            effect: .ownerManaged,
            transition: .drainRestartReprobe,
            requiresExplicitAuthorization: false
        )
        let schema = try fixture.schema.registering(SettingDescriptor(definition: secondaryDefinition))
        let current = try ConfigSnapshot(
            id: fixture.current.id,
            scope: fixture.scope,
            settings: fixture.current.settings + [ConfigurationSetting(
                identity: SettingIdentity(id: secondaryID, scope: fixture.scope),
                value: SettingValue(boolean: false),
                businessOwner: .anisette
            )]
        )
        let draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: current.id,
            context: fixture.plan.validation.context,
            changes: [
                .set(fixture.targetValue, for: SettingIdentity(id: fixture.id, scope: fixture.scope)),
                .set(SettingValue(boolean: true), for: SettingIdentity(id: secondaryID, scope: fixture.scope))
            ]
        )
        let validation = try draft.validate(
            against: current,
            definitions: [fixture.id: fixture.definition, secondaryID: secondaryDefinition],
            expectedRevision: current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        let plan = try ChangePlan(id: ConfigurationFixture.uuid(9), validation: validation)
        let repository = TestConfigurationRepository(
            fixture: fixture,
            current: current,
            schema: schema,
            draft: draft,
            plan: plan
        )
        let log = ConfigurationOwnerEventLog()
        let accountsOwner = RecordingConfigurationOwner(
            observation: try activeObservation(for: plan, scope: fixture.scope),
            label: "M03",
            eventLog: log
        )
        let anisetteOwner = RecordingConfigurationOwner(
            observation: try activeObservation(for: plan, scope: fixture.scope),
            label: "M04",
            eventLog: log
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: schema,
            ownerPorts: [
                .init(owner: .accounts, port: accountsOwner),
                .init(owner: .anisette, port: anisetteOwner)
            ],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(plan)
        let calls = await log.events()
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.active)
        XCTAssertEqual(calls, [
            .init(owner: "M03", event: .drain),
            .init(owner: "M04", event: .drain),
            .init(owner: "M03", event: .apply),
            .init(owner: "M04", event: .apply),
            .init(owner: "M03", event: .restart),
            .init(owner: "M04", event: .restart),
            .init(owner: "M03", event: .reprobe),
            .init(owner: "M04", event: .reprobe)
        ])
    }

    func testRestartFailureReturnsSavedRevisionAndNeverClaimsReadiness() async throws {
        let fixture = try ConfigurationFixture(effect: .restartOwnerService, transition: .restart)
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(
            observation: try fixture.activeObservation(),
            failure: .restart
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)

        XCTAssertEqual(result.savedSnapshot.id, fixture.plan.proposedSnapshotID)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.unknown)
        XCTAssertNil(result.activeRevision)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)
        XCTAssertEqual(result.failure?.code, FailureCode.backendFailure)
        XCTAssertEqual(result.failure?.effectCertainty, EffectCertainty.unknown)
        let events = await owner.events()
        let storedSnapshot = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(events, [.drain, .restart])
        XCTAssertEqual(storedSnapshot.revision, fixture.plan.proposedSnapshotID.revision)
    }

    func testOwnerApplyThatPerformsEffectThenThrowsRemainsUnknown() async throws {
        let fixture = try ConfigurationFixture(effect: .applyLive, transition: .none)
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(
            observation: try fixture.activeObservation(),
            failure: .applyAfterEffect
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        let effects = await owner.performedEffectCount()
        let events = await owner.events()

        XCTAssertEqual(effects, 1)
        XCTAssertEqual(events, [.apply])
        XCTAssertEqual(result.status, .unknown)
        XCTAssertEqual(result.failure?.effectCertainty, .unknown)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .unknown)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)
        XCTAssertNil(result.ownerOutcomes.first?.lastCompletedStep)
    }

    func testOwnerRestartThatPerformsEffectThenThrowsRemainsUnknown() async throws {
        let fixture = try ConfigurationFixture(effect: .restartOwnerService, transition: .restart)
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(
            observation: try fixture.activeObservation(),
            failure: .restartAfterEffect
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        let effects = await owner.performedEffectCount()
        let events = await owner.events()

        XCTAssertEqual(effects, 1)
        XCTAssertEqual(events, [.drain, .restart])
        XCTAssertEqual(result.status, .unknown)
        XCTAssertEqual(result.failure?.effectCertainty, .unknown)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .unknown)
        XCTAssertNil(result.activeRevision)
        XCTAssertFalse(events.contains(.reprobe))
    }

    func testFailureBeforeMutationDispatchDoesNotClaimAnOwnerEffect() async throws {
        let fixture = try ConfigurationFixture(effect: .ownerManaged, transition: .drainRestartReprobe)
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(
            observation: try fixture.activeObservation(),
            failure: .drain
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        let effects = await owner.performedEffectCount()
        let events = await owner.events()

        XCTAssertEqual(events, [.drain])
        XCTAssertEqual(effects, 0)
        XCTAssertEqual(result.status, .effectsPending)
        XCTAssertEqual(result.failure?.effectCertainty, .unavailable)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .effectsPending)
        XCTAssertNil(result.ownerOutcomes.first?.lastCompletedStep)
    }

    func testDifferentScopesCannotOverlapTransitionsForTheSameOwner() async throws {
        let first = try ConfigurationFixture(
            effect: .ownerManaged,
            transition: .drainRestartReprobe,
            accountByte: 2,
            operationByte: 3,
            planByte: 4
        )
        let second = try ConfigurationFixture(
            effect: .ownerManaged,
            transition: .drainRestartReprobe,
            accountByte: 5,
            operationByte: 6,
            planByte: 7
        )
        let repository = MultiScopeConfigurationRepository(fixtures: [first, second])
        let barrier = AsyncBarrier()
        let owner = RecordingConfigurationOwner(
            observation: try first.activeObservation(),
            drainBarrier: barrier,
            firstDrainOnly: true
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: first.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: first.now)
        )

        let firstTask = Task { try await service.apply(first.plan) }
        await barrier.waitUntilEntered()

        do {
            _ = try await service.apply(second.plan)
            XCTFail("A different scope must not overlap the same registered owner transition.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }

        let commits = await repository.commitCount()
        let eventsBeforeRelease = await owner.events()
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(eventsBeforeRelease, [.drain])

        await barrier.release()
        let firstResult = try await firstTask.value
        XCTAssertEqual(firstResult.status, .active)
        let eventsAfterRelease = await owner.events()
        XCTAssertEqual(eventsAfterRelease, [.drain, .apply, .restart, .reprobe])
    }

    func testDisjointOwnersCanTransitionConcurrentlyAcrossScopes() async throws {
        let accountsFixture = try ConfigurationFixture(
            effect: .ownerManaged,
            transition: .drainRestartReprobe,
            accountByte: 2,
            operationByte: 3,
            planByte: 4,
            owner: .accounts
        )
        let anisetteFixture = try ConfigurationFixture(
            effect: .ownerManaged,
            transition: .drainRestartReprobe,
            accountByte: 5,
            operationByte: 6,
            planByte: 7,
            owner: .anisette,
            settingID: "SET-051"
        )
        let combinedSchema = try SettingSchema(descriptors: [
            SettingDescriptor(definition: accountsFixture.definition),
            SettingDescriptor(definition: anisetteFixture.definition)
        ])
        let repository = MultiScopeConfigurationRepository(fixtures: [accountsFixture, anisetteFixture])
        let accountsBarrier = AsyncBarrier()
        let anisetteBarrier = AsyncBarrier()
        let accountsOwner = RecordingConfigurationOwner(
            observation: try accountsFixture.activeObservation(),
            drainBarrier: accountsBarrier
        )
        let anisetteOwner = RecordingConfigurationOwner(
            observation: try anisetteFixture.activeObservation(),
            drainBarrier: anisetteBarrier
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: combinedSchema,
            ownerPorts: [
                .init(owner: .accounts, port: accountsOwner),
                .init(owner: .anisette, port: anisetteOwner)
            ],
            clock: FixedConfigurationClock(date: accountsFixture.now)
        )

        let accountsTask = Task { try await service.apply(accountsFixture.plan) }
        await accountsBarrier.waitUntilEntered()
        let anisetteTask = Task { try await service.apply(anisetteFixture.plan) }
        await anisetteBarrier.waitUntilEntered()

        let commits = await repository.commitCount()
        let accountsDrains = await accountsOwner.retainedDrainCount()
        let anisetteDrains = await anisetteOwner.retainedDrainCount()
        XCTAssertEqual(commits, 2)
        XCTAssertEqual(accountsDrains, 1)
        XCTAssertEqual(anisetteDrains, 1)

        await accountsBarrier.release()
        await anisetteBarrier.release()
        let accountsResult = try await accountsTask.value
        let anisetteResult = try await anisetteTask.value
        XCTAssertEqual(accountsResult.status, .active)
        XCTAssertEqual(anisetteResult.status, .active)
    }

    func testPartialOwnerEffectRemainsTypedAndCannotBeReportedActive() async throws {
        let fixture = try ConfigurationFixture(effect: .applyLive, transition: .none)
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(
            observation: try fixture.activeObservation(),
            failure: .partialApply
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.partiallyApplied)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.failure?.code, FailureCode.partialEffect)
        XCTAssertEqual(result.failure?.effectCertainty, EffectCertainty.partial)
        let events = await owner.events()
        XCTAssertEqual(events, [.apply])
    }

    func testStaleCompareAndSwapRejectsBeforeAnyOwnerDispatch() async throws {
        let fixture = try ConfigurationFixture(effect: .applyLive, transition: .none)
        let advancedID = ConfigSnapshotID(
            scope: fixture.scope.identity,
            schemaVersion: fixture.current.id.schemaVersion,
            revision: ConfigurationRevision(rawValue: fixture.current.revision.rawValue + 1)
        )
        let advancedSnapshot = try ConfigSnapshot(
            id: advancedID,
            scope: fixture.scope,
            settings: fixture.current.settings,
            compatibilityEntries: fixture.current.compatibilityEntries
        )
        let repository = TestConfigurationRepository(fixture: fixture, current: advancedSnapshot)
        let owner = RecordingConfigurationOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        do {
            _ = try await service.apply(fixture.plan)
            XCTFail("Expected the repository CAS to reject the stale plan.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }
        let events = await owner.events()
        let commitCount = await repository.commitCount()
        let storedSnapshot = try await repository.snapshot(fixture.scope)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(commitCount, 1)
        XCTAssertEqual(storedSnapshot, advancedSnapshot, "A stale prepared plan must preserve the newer accepted snapshot.")
    }

    func testPreparedPlanCannotBypassM01ThemeConstraint() async throws {
        let fixture = try ConfigurationFixture(
            effect: .applyLive,
            transition: .reprobe,
            secret: "AABBCC",
            owner: .application,
            settingID: "SET-100"
        )
        let constrainedSchema = try SettingSchema(descriptors: [
            SettingDescriptor(definition: fixture.definition, valueConstraint: .rgbOrRgbaHex)
        ])
        let invalidValue = try SettingValue(string: "not-a-color")
        let candidate = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.draft.context,
            changes: [.set(invalidValue, for: SettingIdentity(id: fixture.id, scope: fixture.scope))]
        )

        // The legacy definition-only validator sees a String of the right kind. The workflow must
        // independently revalidate this already-prepared plan against the complete shared schema.
        let legacyValidation = try candidate.validate(
            against: fixture.current,
            definitions: [fixture.id: fixture.definition],
            expectedRevision: fixture.current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(legacyValidation.isValid)
        let malformedPlan = try ChangePlan(id: ConfigurationFixture.uuid(78), validation: legacyValidation)
        let repository = TestConfigurationRepository(
            fixture: fixture,
            schema: constrainedSchema,
            draft: candidate,
            plan: malformedPlan
        )
        let owner = RecordingConfigurationOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: constrainedSchema,
            ownerPorts: [.init(owner: .application, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        do {
            _ = try await service.apply(malformedPlan)
            XCTFail("A previously prepared plan that violates the registered SET-100 constraint must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }
        let storedSnapshot = try await repository.snapshot(fixture.scope)
        let commitCount = await repository.commitCount()
        let events = await owner.events()
        XCTAssertEqual(storedSnapshot, fixture.current, "Rejected preparation must retain the complete last-good snapshot.")
        XCTAssertEqual(commitCount, 0)
        XCTAssertTrue(events.isEmpty)
    }

    func testMissingOwnerAdapterAndExpiredPlanFailBeforeSaving() async throws {
        let fixture = try ConfigurationFixture(effect: .applyLive, transition: .none)
        let repository = TestConfigurationRepository(fixture: fixture)
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [],
            clock: FixedConfigurationClock(date: fixture.now)
        )
        do {
            _ = try await service.apply(fixture.plan)
            XCTFail("Missing original-owner authority must fail closed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let missingOwnerCommitCount = await repository.commitCount()
        XCTAssertEqual(missingOwnerCommitCount, 0)

        let expired = try ConfigurationFixture(
            effect: .applyLive,
            transition: .none,
            deadline: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let expiredRepository = TestConfigurationRepository(fixture: expired)
        let expiredOwner = RecordingConfigurationOwner(observation: try expired.activeObservation())
        let expiredService = try ConfigurationService(
            repository: expiredRepository,
            schema: expired.schema,
            ownerPorts: [.init(owner: .accounts, port: expiredOwner)],
            clock: FixedConfigurationClock(date: expired.now)
        )
        do {
            _ = try await expiredService.apply(expired.plan)
            XCTFail("Expired frozen context must not be committed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let expiredCommitCount = await expiredRepository.commitCount()
        let expiredOwnerEvents = await expiredOwner.events()
        XCTAssertEqual(expiredCommitCount, 0)
        XCTAssertTrue(expiredOwnerEvents.isEmpty)
    }

    func testDeadlineExpiryAfterDurableCommitLeavesOwnerTransitionPending() async throws {
        let fixture = try ConfigurationFixture(effect: .ownerManaged, transition: .drainRestartReprobe)
        let repository = TestConfigurationRepository(fixture: fixture)
        let barrier = AsyncBarrier()
        let clock = MutableConfigurationClock(fixture.now)
        let owner = RecordingConfigurationOwner(
            observation: try fixture.activeObservation(),
            drainBarrier: barrier
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: clock
        )

        let inFlight = Task { try await service.apply(fixture.plan) }
        await barrier.waitUntilEntered()
        clock.advance(to: fixture.now.addingTimeInterval(600))
        await barrier.release()
        let result = try await inFlight.value

        XCTAssertEqual(result.savedSnapshot.id, fixture.plan.proposedSnapshotID)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.effectsPending)
        XCTAssertEqual(result.failure?.code, FailureCode.deadlineExceeded)
        XCTAssertNil(result.activeRevision)
        let events = await owner.events()
        XCTAssertEqual(events, [.drain])
    }

    func testCancellationDuringDrainKeepsFrozenRevisionAndRetainsOwnerUntilDrainReturns() async throws {
        let fixture = try ConfigurationFixture(effect: .ownerManaged, transition: .drainRestartReprobe)
        let repository = TestConfigurationRepository(fixture: fixture)
        let barrier = AsyncBarrier()
        let owner = RecordingConfigurationOwner(observation: try fixture.activeObservation(), drainBarrier: barrier)
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let inFlight = Task { try await service.apply(fixture.plan) }
        await barrier.waitUntilEntered()
        let committedWhileDraining = try await repository.snapshot(fixture.scope)
        let requestWhileDraining = await owner.lastRequest()
        XCTAssertEqual(committedWhileDraining.id, fixture.plan.proposedSnapshotID)
        XCTAssertEqual(requestWhileDraining?.baseSnapshotID, fixture.current.id)

        do {
            _ = try await service.apply(fixture.plan)
            XCTFail("A second same-scope transition must not race an in-flight plan.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        inFlight.cancel()
        await barrier.release()
        let result = try await inFlight.value
        XCTAssertEqual(result.savedSnapshot.id, fixture.plan.proposedSnapshotID)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.effectsPending)
        XCTAssertEqual(result.failure?.code, FailureCode.cancelled)
        let events = await owner.events()
        let retainedDrains = await owner.retainedDrainCount()
        XCTAssertEqual(events, [.drain])
        XCTAssertEqual(retainedDrains, 0)
    }

    func testOnlyExactIndependentReprobeCanMarkOwnerActive() async throws {
        let fixture = try ConfigurationFixture(effect: .applyLive, transition: .reprobe)
        let wrongRevision = try ConfigurationObservation(
            scope: fixture.scope,
            snapshotID: fixture.plan.proposedSnapshotID,
            sequence: EventSequence(rawValue: 4),
            phase: .saved,
            activeRevision: fixture.current.revision,
            effectCertainty: .confirmed
        )
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(observation: wrongRevision)
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.effectsPending)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.activeRevision, fixture.current.revision)
        XCTAssertEqual(result.ownerOutcomes.first?.status, ConfigurationOwnerApplyStatus.effectsPending)
    }

    func testWrongScopeReprobeAndUnknownOwnerOutcomeNeverClaimActive() async throws {
        let fixture = try ConfigurationFixture(effect: .applyLive, transition: .reprobe)
        let otherScope = try SettingScope(installationID: InstallationID(rawValue: ConfigurationFixture.uuid(90)))
        let wrongScopeObservation = try ConfigurationObservation(
            scope: otherScope,
            snapshotID: ConfigSnapshotID(
                scope: otherScope.identity,
                schemaVersion: fixture.plan.proposedSnapshotID.schemaVersion,
                revision: fixture.plan.proposedSnapshotID.revision
            ),
            sequence: EventSequence(rawValue: 5),
            phase: .active,
            activeRevision: fixture.plan.proposedSnapshotID.revision,
            effectCertainty: .confirmed
        )
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(observation: wrongScopeObservation)
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.unknown)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.failure?.code, FailureCode.staleGeneration)
        XCTAssertEqual(result.failure?.effectCertainty, EffectCertainty.unknown)
    }

    func testNextOperationSettingNeedsNoOwnerAdapterAndDoesNotClaimActivation() async throws {
        let fixture = try ConfigurationFixture(effect: .nextOperation, transition: .none)
        let repository = TestConfigurationRepository(fixture: fixture)
        let service = try ConfigurationService(repository: repository, schema: fixture.schema, ownerPorts: [])

        let result = try await service.apply(fixture.plan)

        XCTAssertEqual(result.savedSnapshot.id, fixture.plan.proposedSnapshotID)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.saved)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .notRequired)
    }

    func testDescriptionsAndFailureReceiptsDoNotExposeConfigurationValues() async throws {
        let secret = "synthetic-portal-token-DO-NOT-LOG"
        let fixture = try ConfigurationFixture(
            effect: .applyLive,
            transition: .none,
            secret: secret
        )
        let repository = TestConfigurationRepository(fixture: fixture)
        let owner = RecordingConfigurationOwner(
            observation: try fixture.activeObservation(),
            failure: .apply
        )
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .accounts, port: owner)],
            clock: FixedConfigurationClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        XCTAssertEqual(result.status, ConfigurationPlanApplyStatus.unknown)
        XCTAssertEqual(result.failure?.effectCertainty, EffectCertainty.unknown)
        XCTAssertFalse(String(describing: result).contains(secret))
        XCTAssertFalse(String(reflecting: result).contains(secret))
        let optionalRequest = await owner.lastRequest()
        let request = try XCTUnwrap(optionalRequest)
        XCTAssertFalse(String(describing: request).contains(secret))
        XCTAssertEqual(request.idempotencyKey, fixture.plan.id)
    }
}

private struct FixedConfigurationClock: ConfigurationWorkflowClock {
    let date: Date
    func now() -> Date { date }
}

private final class MutableConfigurationClock: ConfigurationWorkflowClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(to date: Date) {
        lock.lock()
        defer { lock.unlock() }
        self.date = date
    }
}

private struct ConfigurationFixture {
    let now: Date
    let id: SettingID
    let scope: SettingScope
    let generations: ContextGenerations
    let definition: SettingDefinition
    let schema: SettingSchema
    let current: ConfigSnapshot
    let draft: ConfigDraft
    let plan: ChangePlan
    let targetValue: SettingValue

    init(
        effect: ConfigurationEffect = .ownerManaged,
        transition: ConfigurationTransitionRequirement = .drainRestartReprobe,
        secret: String? = nil,
        deadline: Date? = nil,
        accountByte: UInt8 = 2,
        operationByte: UInt8 = 3,
        planByte: UInt8 = 4,
        owner: ConfigurationModule = .accounts,
        settingID: String = "SET-050",
        requiresExplicitAuthorization: Bool = false
    ) throws {
        now = Date(timeIntervalSince1970: 1_800_000_000)
        id = try SettingID(settingID)
        scope = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(accountByte))
        )
        generations = ContextGenerations(account: AccountGeneration(rawValue: 8))
        let valueKind: SettingValueKind = secret == nil ? .boolean : .string
        let secretValue: SettingValue?
        if let secret {
            secretValue = try SettingValue(string: secret)
        } else {
            secretValue = nil
        }
        definition = try SettingDefinition(
            id: id,
            valueKind: valueKind,
            defaultValue: secretValue.map(ConfigurationDefault.value) ?? .value(SettingValue(boolean: false)),
            businessOwner: owner,
            scopes: [.account],
            migration: .versionedRevalidation,
            effect: effect,
            transition: transition,
            requiresExplicitAuthorization: requiresExplicitAuthorization
        )
        schema = try SettingSchema(descriptors: [SettingDescriptor(definition: definition)])
        let currentID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: SettingSchema.v1Version,
            revision: ConfigurationRevision(rawValue: 5)
        )
        let oldValue: SettingValue
        if let secret {
            oldValue = try SettingValue(string: "old-\(secret)")
        } else {
            oldValue = SettingValue(boolean: false)
        }
        current = try ConfigSnapshot(
            id: currentID,
            scope: scope,
            settings: [ConfigurationSetting(
                identity: SettingIdentity(id: id, scope: scope),
                value: oldValue,
                businessOwner: owner
            )]
        )
        targetValue = secretValue ?? SettingValue(boolean: true)
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(operationByte)),
            scope: scope.identity,
            configurationRevision: current.revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
        draft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: current.id,
            context: context,
            changes: [.set(targetValue, for: SettingIdentity(id: id, scope: scope))]
        )
        let validation = try draft.validate(
            against: current,
            definitions: [id: definition],
            expectedRevision: current.revision.rawValue,
            currentGenerations: generations,
            at: deadline.map { $0.addingTimeInterval(-1) } ?? now
        )
        plan = try ChangePlan(id: Self.uuid(planByte), validation: validation)
    }

    func activeObservation() throws -> ConfigurationObservation {
        try ConfigurationObservation(
            scope: scope,
            snapshotID: plan.proposedSnapshotID,
            sequence: EventSequence(rawValue: 1),
            phase: .active,
            activeRevision: plan.proposedSnapshotID.revision,
            effectCertainty: .confirmed
        )
    }

    func authorizedPlan() throws -> ChangePlan {
        let attemptID = AttemptID(rawValue: plan.id)
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(12)),
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: attemptID,
            generations: generations,
            choice: .approve
        )
        let validationContext = DecisionValidationContext(
            operationID: request.operationID,
            attemptID: attemptID,
            generations: generations
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: validationContext,
            at: MonotonicInstant(uptimeNanoseconds: 100),
            expiresAt: now.addingTimeInterval(30)
        )
        return try plan.authorizing(authorization, at: now)
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private func activeObservation(for plan: ChangePlan, scope: SettingScope) throws -> ConfigurationObservation {
    try ConfigurationObservation(
        scope: scope,
        snapshotID: plan.proposedSnapshotID,
        sequence: EventSequence(rawValue: 1),
        phase: .active,
        activeRevision: plan.proposedSnapshotID.revision,
        effectCertainty: .confirmed
    )
}

private enum OwnerFailurePoint: Equatable {
    case apply
    case applyAfterEffect
    case partialApply
    case restart
    case restartAfterEffect
    case drain
}

private enum OwnerEvent: Equatable {
    case drain
    case apply
    case restart
    case reprobe
}

private struct OwnerEventRecord: Equatable {
    let owner: String
    let event: OwnerEvent
}

private actor ConfigurationOwnerEventLog {
    private var recorded: [OwnerEventRecord] = []
    func append(_ event: OwnerEventRecord) { recorded.append(event) }
    func events() -> [OwnerEventRecord] { recorded }
}

private actor RecordingConfigurationOwner: ConfigurationOwnerTransitionPort {
    private(set) var recordedEvents: [OwnerEvent] = []
    private(set) var recordedRequest: ConfigurationOwnerChangeRequest?
    private var activeDrains = 0
    private var drainCalls = 0
    private var effectsPerformed = 0
    private let observation: ConfigurationObservation
    private let failure: OwnerFailurePoint?
    private let drainBarrier: AsyncBarrier?
    private let firstDrainOnly: Bool
    private let label: String
    private let eventLog: ConfigurationOwnerEventLog?

    init(
        observation: ConfigurationObservation,
        failure: OwnerFailurePoint? = nil,
        drainBarrier: AsyncBarrier? = nil,
        firstDrainOnly: Bool = false,
        label: String = "M03",
        eventLog: ConfigurationOwnerEventLog? = nil
    ) {
        self.observation = observation
        self.failure = failure
        self.drainBarrier = drainBarrier
        self.firstDrainOnly = firstDrainOnly
        self.label = label
        self.eventLog = eventLog
    }

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {
        await record(.drain, request: request)
        drainCalls += 1
        activeDrains += 1
        if failure == .drain {
            activeDrains -= 1
            throw Self.preEffectFailure()
        }
        if !firstDrainOnly || drainCalls == 1 {
            await drainBarrier?.enterAndWait()
        }
        activeDrains -= 1
    }

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        await record(.apply, request: request)
        effectsPerformed += 1
        if failure == .apply || failure == .applyAfterEffect { throw Self.backendFailure() }
        if failure == .partialApply { throw Self.partialFailure() }
    }

    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {
        await record(.restart, request: request)
        effectsPerformed += 1
        if failure == .restart || failure == .restartAfterEffect { throw Self.backendFailure() }
    }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        await record(.reprobe, request: request)
        return observation
    }

    func events() -> [OwnerEvent] { recordedEvents }
    func lastRequest() -> ConfigurationOwnerChangeRequest? { recordedRequest }
    func retainedDrainCount() -> Int { activeDrains }
    func performedEffectCount() -> Int { effectsPerformed }

    private func record(_ event: OwnerEvent, request: ConfigurationOwnerChangeRequest) async {
        recordedEvents.append(event)
        recordedRequest = request
        await eventLog?.append(OwnerEventRecord(owner: label, event: event))
    }

    private static func backendFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .backendFailure,
            phase: .unknown,
            retry: .afterReconciliation,
            effectCertainty: .unknown,
            recoveryAction: .reconcileEffect
        ))
    }

    private static func preEffectFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .backendFailure,
            phase: .unknown,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .startNewAttempt
        ))
    }

    private static func partialFailure() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .partialEffect,
            phase: .unknown,
            retry: .afterReconciliation,
            effectCertainty: .partial,
            recoveryAction: .reconcileEffect
        ))
    }
}

private actor AsyncBarrier {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiting = enteredWaiters
        enteredWaiters.removeAll()
        waiting.forEach { $0.resume() }
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        released = true
        let waiting = releaseWaiters
        releaseWaiters.removeAll()
        waiting.forEach { $0.resume() }
    }
}

private actor TestConfigurationRepository: ConfigurationPort {
    private let fixture: ConfigurationFixture
    private let schema: SettingSchema
    private let draft: ConfigDraft
    private let plan: ChangePlan
    private let commitFailure: FailureCode?
    private let previewBarrier: AsyncBarrier?
    private var current: ConfigSnapshot
    private var commits = 0

    init(
        fixture: ConfigurationFixture,
        commitFailure: FailureCode? = nil,
        current: ConfigSnapshot? = nil,
        schema: SettingSchema? = nil,
        draft: ConfigDraft? = nil,
        plan: ChangePlan? = nil,
        previewBarrier: AsyncBarrier? = nil
    ) {
        self.fixture = fixture
        self.commitFailure = commitFailure
        self.schema = schema ?? fixture.schema
        self.draft = draft ?? fixture.draft
        self.plan = plan ?? fixture.plan
        self.previewBarrier = previewBarrier
        self.current = current ?? fixture.current
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard scope == current.scope else { throw Self.failure(.staleGeneration, scope: scope.identity) }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        guard draft == self.draft, expectedRevision == current.revision.rawValue else {
            throw Self.failure(.staleGeneration, scope: draft.scope.identity)
        }
        await previewBarrier?.enterAndWait()
        return plan
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        commits += 1
        if let commitFailure { throw Self.failure(commitFailure, scope: plan.scope.identity) }
        try plan.validateForCommit(
            current: current,
            currentGenerations: plan.validation.context.generations,
            at: fixture.now
        )
        var settings = current.settings
        for change in plan.validation.changes {
            switch change.action {
            case .set(let value):
                let setting = ConfigurationSetting(
                    identity: change.identity,
                    value: value,
                    businessOwner: fixture.definition.businessOwner
                )
                if let index = settings.firstIndex(where: { $0.identity.id == change.identity.id }) {
                    settings[index] = setting
                } else {
                    settings.append(setting)
                }
            case .reset:
                settings.removeAll { $0.identity.id == change.identity.id }
            }
        }
        current = try ConfigSnapshot(
            id: plan.proposedSnapshotID,
            scope: plan.scope,
            settings: try settings.map { setting in
                guard let definition = schema.registry.descriptor(for: setting.identity.id)?.definition else {
                    throw Self.failure(.invalidInput, scope: setting.identity.scope.identity)
                }
                return ConfigurationSetting(
                    identity: setting.identity,
                    value: setting.value,
                    businessOwner: definition.businessOwner
                )
            },
            compatibilityEntries: current.compatibilityEntries
        )
        return current
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        guard scope == fixture.scope else { throw Self.failure(.staleGeneration, scope: scope.identity) }
        return plan
    }

    func commitCount() -> Int { commits }

    private static func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: code,
            phase: .committing,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .repairConfiguration
        ), scope: scope)
    }
}

private actor MultiScopeConfigurationRepository: ConfigurationPort {
    private let fixtures: [SettingScope: ConfigurationFixture]
    private var snapshots: [SettingScope: ConfigSnapshot]
    private var commits = 0

    init(fixtures: [ConfigurationFixture]) {
        self.fixtures = Dictionary(uniqueKeysWithValues: fixtures.map { ($0.scope, $0) })
        snapshots = Dictionary(uniqueKeysWithValues: fixtures.map { ($0.scope, $0.current) })
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard let snapshot = snapshots[scope] else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        return snapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        guard let fixture = fixtures[draft.scope], draft == fixture.draft,
              expectedRevision == fixture.current.revision.rawValue else {
            throw Self.failure(.staleGeneration, scope: draft.scope.identity)
        }
        return fixture.plan
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        commits += 1
        guard let fixture = fixtures[plan.scope], let current = snapshots[plan.scope] else {
            throw Self.failure(.staleGeneration, scope: plan.scope.identity)
        }
        try plan.validateForCommit(
            current: current,
            currentGenerations: plan.validation.context.generations,
            at: fixture.now
        )
        var settings = current.settings
        for change in plan.validation.changes {
            switch change.action {
            case .set(let value):
                guard let definition = fixture.schema.registry.descriptor(for: change.identity.id)?.definition else {
                    throw Self.failure(.invalidInput, scope: change.identity.scope.identity)
                }
                let setting = ConfigurationSetting(
                    identity: change.identity,
                    value: value,
                    businessOwner: definition.businessOwner
                )
                if let index = settings.firstIndex(where: { $0.identity.id == change.identity.id }) {
                    settings[index] = setting
                } else {
                    settings.append(setting)
                }
            case .reset:
                settings.removeAll { $0.identity.id == change.identity.id }
            }
        }
        let snapshot = try ConfigSnapshot(
            id: plan.proposedSnapshotID,
            scope: plan.scope,
            settings: settings,
            compatibilityEntries: current.compatibilityEntries
        )
        snapshots[plan.scope] = snapshot
        return snapshot
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        guard let fixture = fixtures[scope] else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        return fixture.plan
    }

    func commitCount() -> Int { commits }

    private static func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: code,
            phase: .committing,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .repairConfiguration
        ), scope: scope)
    }
}
