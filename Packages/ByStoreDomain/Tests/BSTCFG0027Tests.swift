import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0027Tests: XCTestCase {
    func testSettingIDIsTypedAndRejectsMalformedIdentifiers() throws {
        XCTAssertEqual(try SettingID("SET-001").rawValue, "SET-001")
        XCTAssertEqual(try SettingID("SET-187").rawValue, "SET-187")
        for rawValue in ["set-001", "SET-000", "SET-1000", "SET-01A", "M02", "SET-１２３"] {
            XCTAssertThrowsError(try SettingID(rawValue)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
    }

    func testSettingScopeRepresentsAcceptedDurableScopesWithoutSessionOrOSScopes() throws {
        let installation = Fixture.installationID(1)
        let account = Fixture.accountID(2)
        let teamID = AppleTeamID(rawValue: "TEAM-ABC")
        let device = Fixture.deviceID(3)
        let source = Fixture.sourceID(4)
        let provider = ProviderID(rawValue: "remote")

        let global = try SettingScope(installationID: installation)
        let accountScope = try SettingScope(installationID: installation, accountID: account)
        let providerScope = try SettingScope(
            installationID: installation,
            accountID: account,
            providerID: provider
        )
        let teamScope = try SettingScope(installationID: installation, accountID: account, teamID: teamID)
        let deviceScope = try SettingScope(installationID: installation, deviceID: device)
        let appKey = InstalledApplicationKey(
            deviceID: device,
            effectiveBundleID: EffectiveBundleID(rawValue: "org.example.app")
        )
        let appScope = try SettingScope(
            installationID: installation,
            deviceID: device,
            appID: .installed(appKey)
        )
        let sourceScope = try SettingScope(installationID: installation, sourceID: source)

        XCTAssertEqual(global.kind, .global)
        XCTAssertEqual(accountScope.kind, .account)
        XCTAssertEqual(providerScope.kind, .accountProvider)
        XCTAssertEqual(teamScope.kind, .team)
        XCTAssertEqual(deviceScope.kind, .device)
        XCTAssertEqual(appScope.kind, .application)
        XCTAssertEqual(sourceScope.kind, .source)
        XCTAssertNil(global.providerID)
        XCTAssertEqual(providerScope.providerID, provider)
        XCTAssertFalse(SettingScopeKind.allCases.contains { $0.rawValue == "session" })
        XCTAssertFalse(SettingScopeKind.allCases.contains { $0.rawValue == "osOwned" })
    }

    func testSettingScopeRejectsUnsupportedCompositeAndMalformedProviderScopes() throws {
        let installation = Fixture.installationID(5)
        let account = Fixture.accountID(6)
        let device = Fixture.deviceID(7)
        let invalidComposite = try Scope(
            installationID: installation,
            accountID: account,
            deviceID: device
        )
        XCTAssertThrowsError(try SettingScope(identity: invalidComposite)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let missingAccount = try Scope(installationID: installation)
        XCTAssertThrowsError(try SettingScope(
            identity: missingAccount,
            providerID: ProviderID(rawValue: "remote")
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try SettingScope(
            installationID: installation,
            accountID: account,
            providerID: ProviderID(rawValue: "")
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try Scope(
            installationID: installation,
            teamID: AppleTeamID(rawValue: "TEAM-ABC")
        )) {
            XCTAssertEqual($0 as? ScopeError, .teamRequiresAccount)
        }
    }

    func testSettingValuesAreTypedBoundedFiniteAndRedacted() throws {
        let secret = "synthetic-secret-value"
        let text = try SettingValue(string: secret)
        XCTAssertEqual(text.kind, .string)
        XCTAssertEqual(text.stringValue, secret)
        XCTAssertFalse(String(describing: text).contains(secret))
        XCTAssertFalse(String(reflecting: text).contains(secret))
        XCTAssertThrowsError(try SettingValue(decimal: .nan))
        XCTAssertThrowsError(try SettingValue(decimal: .infinity))
        XCTAssertThrowsError(try SettingValue(string: String(repeating: "x", count: 4_097)))
        XCTAssertThrowsError(try SettingValue(string: "bad\nvalue"))
        XCTAssertThrowsError(try SettingValue(stringList: Array(repeating: "x", count: 257)))

        let map = try SettingStringMap(entries: [
            SettingMapEntry(key: "X-Mode", value: "safe"),
            SettingMapEntry(key: "Accept", value: "application/json")
        ])
        XCTAssertEqual(map.entries.map(\.key), ["Accept", "X-Mode"])
        XCTAssertThrowsError(try SettingStringMap(entries: [
            SettingMapEntry(key: "Accept", value: "one"),
            SettingMapEntry(key: "accept", value: "two")
        ]))
        XCTAssertFalse(String(describing: map).contains("application/json"))
    }

    func testSettingDefinitionCarriesCrosswalkMetadataWithoutConcreteDefaults() throws {
        let fixture = try Fixture()
        let definition = try fixture.definition(
            defaultValue: .value(SettingValue(boolean: false)),
            allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
            migration: .explicitAliasMapping,
            effect: .invalidateGeneration,
            transition: .drainRestartReprobe,
            requiresAuthorization: true
        )
        XCTAssertEqual(definition.id, fixture.settingID)
        XCTAssertEqual(definition.valueKind, .boolean)
        XCTAssertEqual(definition.businessOwner, .accounts)
        XCTAssertEqual(definition.writer, .configuration)
        XCTAssertEqual(definition.scopes, [.account])
        XCTAssertEqual(definition.migration, .explicitAliasMapping)
        XCTAssertEqual(definition.effect, .invalidateGeneration)
        XCTAssertEqual(definition.transition, .drainRestartReprobe)
        XCTAssertTrue(definition.requiresExplicitAuthorization)

        XCTAssertThrowsError(try fixture.definition(
            defaultValue: .value(try SettingValue(string: "wrong type"))
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testSnapshotBindsScopeSchemaRevisionAndCopiesImmutableValues() throws {
        let fixture = try Fixture()
        var settings = fixture.current.settings
        let snapshot = try ConfigSnapshot(
            id: fixture.snapshotID,
            scope: fixture.scope,
            settings: settings
        )
        settings.removeAll()
        XCTAssertEqual(snapshot.settings.count, 1)
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertEqual(snapshot.revision.rawValue, 7)
        XCTAssertEqual(snapshot.setting(fixture.settingID)?.value.booleanValue, false)
        XCTAssertEqual(snapshot.id.scope, fixture.scope.identity)
        XCTAssertFalse(String(describing: snapshot).contains("false"))
    }

    func testSnapshotRejectsForeignScopeDuplicateSettingsAndOversizedCompatibilityMap() throws {
        let fixture = try Fixture()
        let otherScope = try SettingScope(
            installationID: Fixture.installationID(20),
            accountID: Fixture.accountID(21)
        )
        XCTAssertThrowsError(try ConfigSnapshot(
            id: fixture.snapshotID,
            scope: otherScope,
            settings: fixture.current.settings
        ))

        let repeated = fixture.current.settings[0]
        XCTAssertThrowsError(try ConfigSnapshot(
            id: fixture.snapshotID,
            scope: fixture.scope,
            settings: [repeated, repeated]
        ))
        let compatibility = try (0..<257).map { index in
            try ConfigurationCompatibilityEntry(
                legacyKey: "legacy-\(index)",
                value: SettingValue(boolean: true)
            )
        }
        XCTAssertThrowsError(try ConfigSnapshot(
            id: fixture.snapshotID,
            scope: fixture.scope,
            settings: [],
            compatibilityEntries: compatibility
        ))
    }

    func testDraftBindsBaseRevisionScopeAndFrozenContext() throws {
        let fixture = try Fixture()
        XCTAssertNoThrow(try fixture.draft())

        let differentScope = try SettingScope(
            installationID: Fixture.installationID(22),
            accountID: Fixture.accountID(23)
        )
        XCTAssertThrowsError(try ConfigDraft(
            scope: differentScope,
            baseSnapshotID: fixture.snapshotID,
            context: fixture.context,
            changes: [fixture.change(to: true)]
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongRevisionContext = try fixture.context(configurationRevision: ConfigurationRevision(rawValue: 6))
        XCTAssertThrowsError(try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: fixture.snapshotID,
            context: wrongRevisionContext,
            changes: [fixture.change(to: true)]
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        XCTAssertThrowsError(try fixture.draft(changes: [
            fixture.change(to: true), fixture.change(to: false)
        ])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testValidDraftProducesTypedValidationAndRevisionBoundPlan() throws {
        let fixture = try Fixture()
        let validation = try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition()],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(validation.isValid)
        XCTAssertEqual(validation.status, .valid)
        XCTAssertEqual(validation.baseSnapshotID, fixture.snapshotID)
        XCTAssertEqual(validation.proposedSnapshotID?.revision.rawValue, 8)
        XCTAssertEqual(validation.affectedOwners, [.accounts])
        XCTAssertEqual(validation.effects, [.nextOperation])
        XCTAssertFalse(validation.requiresExplicitAuthorization)

        let plan = try ChangePlan(id: Fixture.uuid(30), validation: validation)
        XCTAssertEqual(plan.baseSnapshotID, fixture.snapshotID)
        XCTAssertEqual(plan.proposedSnapshotID.revision.rawValue, 8)
        XCTAssertFalse(plan.isAuthorized)
        XCTAssertFalse(String(describing: plan).contains("synthetic-setting-secret"))
    }

    func testInvalidValueAndUnknownSettingAreReportedWithoutChangingSnapshot() throws {
        let fixture = try Fixture()
        let invalidValue = try SettingValue(string: "wrong type")
        let invalidDraft = try fixture.draft(changes: [
            .set(invalidValue, for: fixture.identity)
        ])
        let validation = try invalidDraft.validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition()],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(validation.isValid)
        XCTAssertEqual(validation.issues.map(\.code), [.wrongValueType])
        XCTAssertEqual(fixture.current.id.revision.rawValue, 7)
        XCTAssertEqual(fixture.current.setting(fixture.settingID)?.value.booleanValue, false)

        let unknownID = try SettingID("SET-187")
        let unknownIdentity = SettingIdentity(id: unknownID, scope: fixture.scope)
        let unknownDraft = try fixture.draft(changes: [.set(SettingValue(boolean: true), for: unknownIdentity)])
        let unknownValidation = try unknownDraft.validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition()],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertEqual(unknownValidation.issues.map(\.code), [.unknownSetting])
    }

    func testWrongWriterOwnerAndScopeCandidatesAreRejectedDeterministically() throws {
        let fixture = try Fixture()
        let wrongWriter = try fixture.definition(writer: .accounts)
        let writerResult = try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: wrongWriter],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertEqual(writerResult.issues.map(\.code), [.wrongWriter])

        let wrongOwnerSnapshot = try fixture.snapshot(owner: .anisette)
        let ownerResult = try fixture.draft().validate(
            against: wrongOwnerSnapshot,
            definitions: [fixture.settingID: fixture.definition()],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertEqual(ownerResult.issues.map(\.code), [.wrongOwner])

        let wrongScopeDefinition = try fixture.definition(scopes: [.global])
        let scopeResult = try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: wrongScopeDefinition],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertEqual(scopeResult.issues.map(\.code), [.wrongScope])
    }

    func testStaleRevisionAndGenerationFailBeforeAPlanCanBeProduced() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition()],
            expectedRevision: 6,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let staleGenerations = ContextGenerations(account: AccountGeneration(rawValue: 8))
        XCTAssertThrowsError(try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition()],
            expectedRevision: 7,
            currentGenerations: staleGenerations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testExpiredDraftThrowsDeadlineFailure() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition()],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.context.deadline.instant
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testCancelledDraftThrowsCancellationFailure() async throws {
        let fixture = try Fixture()
        let task = Task {
            try fixture.draft().validate(
                against: fixture.current,
                definitions: [fixture.settingID: fixture.definition()],
                expectedRevision: 7,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation failure")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
    }

    func testAuthorizationIsBoundToPlanScopeRevisionGenerationAndExpiry() throws {
        let fixture = try Fixture()
        let validation = try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition(requiresAuthorization: true)],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        let plan = try ChangePlan(id: Fixture.uuid(31), validation: validation)
        let requestID = DecisionID(rawValue: Fixture.uuid(32))
        let attemptID = AttemptID(rawValue: Fixture.uuid(33))
        let monotonicNow = MonotonicInstant(uptimeNanoseconds: 100)
        let request = try DecisionRequest(
            id: requestID,
            operationID: fixture.context.operationID,
            attemptID: attemptID,
            generations: fixture.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 500)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: requestID,
            operationID: fixture.context.operationID,
            attemptID: attemptID,
            generations: fixture.generations,
            choice: .approve
        )
        let decisionContext = DecisionValidationContext(
            operationID: fixture.context.operationID,
            attemptID: attemptID,
            generations: fixture.generations
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: decisionContext,
            at: monotonicNow,
            expiresAt: fixture.now.addingTimeInterval(300)
        )
        let authorizedPlan = try plan.authorizing(authorization, at: fixture.now)
        XCTAssertTrue(authorizedPlan.isAuthorized)
        try authorization.validate(for: authorizedPlan, at: fixture.now)

        let otherPlan = try ChangePlan(id: Fixture.uuid(34), validation: validation)
        XCTAssertThrowsError(try authorization.validate(for: otherPlan, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try authorization.validate(for: authorizedPlan, at: authorization.expiresAt)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(String(describing: authorization).contains("approve"))
    }

    func testDeniedOrWrongAttemptAuthorizationCannotBeConstructed() throws {
        let fixture = try Fixture()
        let validation = try fixture.draft().validate(
            against: fixture.current,
            definitions: [fixture.settingID: fixture.definition(requiresAuthorization: true)],
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        let plan = try ChangePlan(id: Fixture.uuid(35), validation: validation)
        let requestID = DecisionID(rawValue: Fixture.uuid(36))
        let attemptID = AttemptID(rawValue: Fixture.uuid(37))
        let request = try DecisionRequest(
            id: requestID,
            operationID: fixture.context.operationID,
            attemptID: attemptID,
            generations: fixture.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000)),
            choices: [.approve]
        )
        let wrongAttempt = AttemptID(rawValue: Fixture.uuid(38))
        let answer = DecisionAnswer(
            requestID: requestID,
            operationID: fixture.context.operationID,
            attemptID: wrongAttempt,
            generations: fixture.generations,
            choice: .approve
        )
        let context = DecisionValidationContext(
            operationID: fixture.context.operationID,
            attemptID: attemptID,
            generations: fixture.generations
        )
        XCTAssertThrowsError(try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: context,
            at: MonotonicInstant(uptimeNanoseconds: 10),
            expiresAt: fixture.now.addingTimeInterval(100)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
    }

    func testExternalPortConformerUsesExactFourOperationContract() async throws {
        let fixture = try Fixture()
        let port: any ConfigurationPort = try SyntheticConfigurationPort(fixture: fixture)
        let current = try await port.snapshot(fixture.scope)
        XCTAssertEqual(current.id, fixture.snapshotID)

        let draft = try fixture.draft()
        let plan = try await port.preview(draft, expectedRevision: 7)
        XCTAssertEqual(plan.baseSnapshotID, fixture.snapshotID)
        XCTAssertEqual(plan.proposedSnapshotID.revision.rawValue, 8)
        let committed = try await port.commit(plan)
        XCTAssertEqual(committed.revision.rawValue, 8)
        XCTAssertEqual(committed.setting(fixture.settingID)?.value.booleanValue, true)
    }

    func testImportCandidateUsesExactArtifactRefAndDoesNotActivateOrVerifyIt() async throws {
        let fixture = try Fixture()
        let port = try SyntheticConfigurationPort(fixture: fixture)
        let artifact = try fixture.artifact()
        await port.registerImportCandidate(artifactID: artifact.id, scope: fixture.scope, changes: [fixture.change(to: true)])

        let candidatePlan = try await port.importCandidate(artifact, scope: fixture.scope)
        let persistedAfterImport = await port.persistedSnapshot()
        let activeAfterImport = await port.activeSnapshot()
        let candidate = try XCTUnwrap(candidatePlan.importCandidate)
        XCTAssertEqual(candidatePlan.importCandidate?.artifact, artifact)
        XCTAssertEqual(candidatePlan.importCandidate?.artifact.id, artifact.id)
        XCTAssertEqual(candidatePlan.scope, fixture.scope)
        XCTAssertEqual(persistedAfterImport.id, fixture.snapshotID)
        XCTAssertEqual(activeAfterImport.id, fixture.snapshotID)
        XCTAssertNil(candidatePlan.authorization)
        XCTAssertFalse(String(describing: candidate).contains("opaque-storage"))
    }

    func testImportCandidateRejectsWrongTargetScope() async throws {
        let fixture = try Fixture()
        let port = try SyntheticConfigurationPort(fixture: fixture)
        let artifact = try fixture.artifact()
        let otherScope = try SettingScope(
            installationID: Fixture.installationID(40),
            accountID: Fixture.accountID(41)
        )
        await port.registerImportCandidate(artifactID: artifact.id, scope: otherScope, changes: [fixture.change(to: true)])
        do {
            _ = try await port.importCandidate(artifact, scope: fixture.scope)
            XCTFail("Expected scope rejection")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
        }
        let persisted = await port.persistedSnapshot()
        XCTAssertEqual(persisted.id, fixture.snapshotID)
    }

    func testImportCandidateRejectsMalformedArtifactReference() throws {
        let fixture = try Fixture()
        let invalidID = ArtifactID(
            digest: ArtifactContentDigest(digest: try fixture.sha256(44)),
            kind: ArtifactKindID(rawValue: "bad kind")
        )
        XCTAssertThrowsError(try ArtifactRef(
            id: invalidID,
            byteCount: 10,
            storageReferenceID: Fixture.uuid(45)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testInjectedPersistenceFailurePreservesLastGoodSnapshot() async throws {
        let fixture = try Fixture()
        let port = try SyntheticConfigurationPort(fixture: fixture)
        let plan = try await port.preview(fixture.draft(), expectedRevision: 7)
        await port.failNextCommit()

        do {
            _ = try await port.commit(plan)
            XCTFail("Expected injected persistence failure")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .persistenceFailure)
            XCTAssertEqual((error as? Failure)?.effectCertainty, .unavailable)
        }
        let persisted = await port.persistedSnapshot()
        let evidence = await port.recoveryEvidence()
        XCTAssertEqual(persisted.id, fixture.snapshotID)
        XCTAssertEqual(persisted.setting(fixture.settingID)?.value.booleanValue, false)
        XCTAssertEqual(evidence?.lastGoodSnapshotID, fixture.snapshotID)
    }

    func testInjectedCleanupFailurePreservesPrimaryFailureAndLastGoodSnapshot() async throws {
        let fixture = try Fixture()
        let port = try SyntheticConfigurationPort(fixture: fixture)
        let artifact = try fixture.artifact()
        let primary = fixture.failure(.integrityFailure, domain: .configuration)
        let cleanup = fixture.failure(.persistenceFailure, domain: .persistence)
        await port.failImport(primary: primary, cleanup: cleanup)

        do {
            _ = try await port.importCandidate(artifact, scope: fixture.scope)
            XCTFail("Expected injected import failure")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .integrityFailure)
        }
        let recoveredEvidence = await port.recoveryEvidence()
        let evidence = try XCTUnwrap(recoveredEvidence)
        XCTAssertEqual(evidence.primaryFailure.code, .integrityFailure)
        XCTAssertEqual(evidence.cleanupFailure?.code, .persistenceFailure)
        XCTAssertEqual(evidence.lastGoodSnapshotID, fixture.snapshotID)
        let persisted = await port.persistedSnapshot()
        XCTAssertEqual(persisted.id, fixture.snapshotID)
    }

    func testObservationSeparatesSavedRevisionFromEffectAdoption() throws {
        let fixture = try Fixture()
        let saved = try ConfigurationObservation(
            scope: fixture.scope,
            snapshotID: fixture.snapshotID,
            sequence: EventSequence(rawValue: 1),
            phase: .effectsPending,
            activeRevision: ConfigurationRevision(rawValue: 6),
            effectCertainty: .confirmed
        )
        XCTAssertEqual(saved.snapshotID.revision.rawValue, 7)
        XCTAssertEqual(saved.activeRevision?.rawValue, 6)
        XCTAssertNotEqual(saved.activeRevision, saved.snapshotID.revision)

        XCTAssertThrowsError(try ConfigurationObservation(
            scope: fixture.scope,
            snapshotID: fixture.snapshotID,
            sequence: EventSequence(rawValue: 2),
            phase: .partiallyApplied,
            activeRevision: fixture.snapshotID.revision,
            effectCertainty: .partial
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testObservationCursorAcceptsNewSequenceAndRejectsDuplicateStaleAndCrossScopeEvents() throws {
        let fixture = try Fixture()
        let cursor = try ConfigurationObservationCursor(
            scope: fixture.scope,
            snapshotID: fixture.snapshotID,
            sequence: EventSequence(rawValue: 1)
        )
        let sameRevisionNextState = try ConfigurationObservation(
            scope: fixture.scope,
            snapshotID: fixture.snapshotID,
            sequence: EventSequence(rawValue: 2),
            phase: .active,
            activeRevision: fixture.snapshotID.revision,
            effectCertainty: .confirmed
        )
        let advanced = try cursor.advancing(to: sameRevisionNextState)
        XCTAssertEqual(advanced.sequence.rawValue, 2)

        XCTAssertThrowsError(try advanced.advancing(to: sameRevisionNextState)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let staleID = ConfigSnapshotID(
            scope: fixture.scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 6)
        )
        let stale = try ConfigurationObservation(
            scope: fixture.scope,
            snapshotID: staleID,
            sequence: EventSequence(rawValue: 3),
            phase: .saved,
            effectCertainty: .confirmed
        )
        XCTAssertThrowsError(try cursor.advancing(to: stale)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let foreignScope = try SettingScope(
            installationID: Fixture.installationID(50),
            accountID: Fixture.accountID(51)
        )
        let foreignID = ConfigSnapshotID(
            scope: foreignScope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 8)
        )
        let foreign = try ConfigurationObservation(
            scope: foreignScope,
            snapshotID: foreignID,
            sequence: EventSequence(rawValue: 4),
            phase: .saved,
            effectCertainty: .confirmed
        )
        XCTAssertThrowsError(try cursor.advancing(to: foreign)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testMigrationEvidenceRequiresVersionedRedactedOutcomes() throws {
        let fixture = try Fixture()
        let unchanged = try ConfigurationMigrationEvidence(
            sourceSchemaVersion: 1,
            targetSchemaVersion: 1,
            outcome: .unchanged
        )
        XCTAssertEqual(unchanged.outcome, .unchanged)
        let migrated = try ConfigurationMigrationEvidence(
            sourceSchemaVersion: 1,
            targetSchemaVersion: 2,
            outcome: .migrated,
            migratedSettingIDs: [fixture.settingID],
            defaultedCount: 1,
            quarantinedCount: 1
        )
        XCTAssertEqual(migrated.migratedSettingIDs, [fixture.settingID])
        XCTAssertThrowsError(try ConfigurationMigrationEvidence(
            sourceSchemaVersion: 2,
            targetSchemaVersion: 1,
            outcome: .migrated
        ))
        XCTAssertThrowsError(try ConfigurationMigrationEvidence(
            sourceSchemaVersion: 1,
            targetSchemaVersion: 2,
            outcome: .failed
        ))
        XCTAssertFalse(String(describing: migrated).contains("synthetic-setting-secret"))
    }

    func testRecoveryEvidenceRetainsLastGoodAndSeparatesCleanupFailure() throws {
        let fixture = try Fixture()
        let candidate = ConfigSnapshotID(
            scope: fixture.scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 8)
        )
        let evidence = try ConfigurationRecoveryEvidence(
            scope: fixture.scope,
            lastGoodSnapshotID: fixture.snapshotID,
            candidateSnapshotID: candidate,
            primaryFailure: fixture.failure(.persistenceFailure, domain: .persistence),
            cleanupFailure: fixture.failure(.unknownOutcome, domain: .persistence),
            effectCertainty: .unknown
        )
        XCTAssertEqual(evidence.lastGoodSnapshotID, fixture.snapshotID)
        XCTAssertEqual(evidence.candidateSnapshotID, candidate)
        XCTAssertEqual(evidence.primaryFailure.code, .persistenceFailure)
        XCTAssertEqual(evidence.cleanupFailure?.code, .unknownOutcome)
    }

    func testTypedFailuresAndPublicValuesAreRedactedAndNotSecretCodable() throws {
        let fixture = try Fixture()
        let secret = "synthetic-secret-value"
        let value = try SettingValue(string: secret)
        let identity = fixture.identity
        let change = SettingChange.set(value, for: identity)
        let draft = try fixture.draft(changes: [change])
        let failure = fixture.failure(.invalidInput, domain: .configuration)

        XCTAssertEqual(failure.domain, .configuration)
        XCTAssertEqual(failure.code, .invalidInput)
        XCTAssertFalse(String(describing: change).contains(secret))
        XCTAssertFalse(String(reflecting: draft).contains(secret))
        XCTAssertFalse(String(describing: failure).contains(secret))
        XCTAssertFalse(SettingValue.self is any Codable.Type)
        XCTAssertFalse(ConfigurationSetting.self is any Codable.Type)
        XCTAssertFalse(ConfigDraft.self is any Codable.Type)
        XCTAssertFalse(ConfigSnapshot.self is any Codable.Type)
        XCTAssertFalse(ChangePlan.self is any Codable.Type)
        XCTAssertFalse(ConfigurationImportCandidate.self is any Codable.Type)
    }

    func testAllPublicContractsAreSendableAndHaveNoEffectOrPersistenceImplementation() throws {
        requireSendable(ConfigurationPort.self)
        requireSendable(SettingScope.self)
        requireSendable(SettingDefinition.self)
        requireSendable(SettingValue.self)
        requireSendable(ConfigurationSetting.self)
        requireSendable(ConfigSnapshot.self)
        requireSendable(ConfigDraft.self)
        requireSendable(ConfigurationValidation.self)
        requireSendable(ChangePlan.self)
        requireSendable(ConfigurationChangeAuthorization.self)
        requireSendable(ConfigurationImportCandidate.self)
        requireSendable(ConfigurationObservation.self)
        requireSendable(ConfigurationObservationCursor.self)
        requireSendable(ConfigurationMigrationEvidence.self)
        requireSendable(ConfigurationRecoveryEvidence.self)

        let source = try String(contentsOfFile: Fixture.configurationSourcePath, encoding: .utf8)
        XCTAssertFalse(source.contains("NSManagedObject"))
        XCTAssertFalse(source.contains("UnsafeMutableRawPointer"))
        XCTAssertFalse(source.contains("import CoreData"))
        XCTAssertFalse(source.contains("import UIKit"))
        XCTAssertFalse(source.contains("import SwiftUI"))
    }
}

private struct Fixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let settingID: SettingID
    let scope: SettingScope
    let generations: ContextGenerations
    let context: FrozenContext
    let snapshotID: ConfigSnapshotID
    let current: ConfigSnapshot

    static var configurationSourcePath: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Settings/ConfigurationPort.swift")
            .path
    }

    init() throws {
        settingID = try SettingID("SET-050")
        scope = try SettingScope(
            installationID: Self.installationID(1),
            accountID: Self.accountID(2)
        )
        generations = ContextGenerations(account: AccountGeneration(rawValue: 4))
        context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: ConfigurationRevision(rawValue: 7),
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
        snapshotID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 7)
        )
        current = try ConfigSnapshot(
            id: snapshotID,
            scope: scope,
            settings: [
                ConfigurationSetting(
                    identity: SettingIdentity(id: settingID, scope: scope),
                    value: SettingValue(boolean: false),
                    businessOwner: .accounts
                )
            ]
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func installationID(_ value: UInt8) -> InstallationID {
        InstallationID(rawValue: uuid(value))
    }

    static func accountID(_ value: UInt8) -> AccountID {
        AccountID(rawValue: uuid(value))
    }

    static func deviceID(_ value: UInt8) -> DeviceID {
        DeviceID(rawValue: uuid(value))
    }

    static func sourceID(_ value: UInt8) -> SourceID {
        SourceID(rawValue: uuid(value))
    }

    var identity: SettingIdentity { SettingIdentity(id: settingID, scope: scope) }

    func context(
        configurationRevision: ConfigurationRevision? = nil,
        generations: ContextGenerations? = nil,
        deadline: Date? = nil
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: context.operationID,
            scope: scope.identity,
            configurationRevision: configurationRevision ?? snapshotID.revision,
            generations: generations ?? self.generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
    }

    func draft(
        changes: [SettingChange]? = nil,
        scope: SettingScope? = nil,
        baseSnapshotID: ConfigSnapshotID? = nil,
        context: FrozenContext? = nil
    ) throws -> ConfigDraft {
        let selectedScope = scope ?? self.scope
        return try ConfigDraft(
            scope: selectedScope,
            baseSnapshotID: baseSnapshotID ?? snapshotID,
            context: context ?? self.context,
            changes: changes ?? [change(to: true)]
        )
    }

    func change(to value: Bool) -> SettingChange {
        .set(SettingValue(boolean: value), for: identity)
    }

    func definition(
        owner: ConfigurationModule = .accounts,
        writer: ConfigurationModule = .configuration,
        scopes: Set<SettingScopeKind> = [.account],
        defaultValue: ConfigurationDefault = .absent,
        allowedValues: [SettingValue]? = [SettingValue(boolean: false), SettingValue(boolean: true)],
        migration: ConfigurationMigrationPolicy = .versionedRevalidation,
        effect: ConfigurationEffect = .nextOperation,
        transition: ConfigurationTransitionRequirement = .none,
        requiresAuthorization: Bool = false
    ) throws -> SettingDefinition {
        try SettingDefinition(
            id: settingID,
            valueKind: .boolean,
            defaultValue: defaultValue,
            allowedValues: allowedValues,
            businessOwner: owner,
            writer: writer,
            scopes: scopes,
            migration: migration,
            effect: effect,
            transition: transition,
            requiresExplicitAuthorization: requiresAuthorization
        )
    }

    func snapshot(owner: ConfigurationModule) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: snapshotID,
            scope: scope,
            settings: [
                ConfigurationSetting(
                    identity: identity,
                    value: SettingValue(boolean: false),
                    businessOwner: owner
                )
            ]
        )
    }

    func artifact() throws -> ArtifactRef {
        try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: try sha256(40)),
                kind: ArtifactKindID(rawValue: "config-json")
            ),
            byteCount: 512,
            storageReferenceID: Self.uuid(41)
        )
    }

    func sha256(_ byte: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: byte, count: 32))
    }

    func failure(_ code: FailureCode, domain: FailureDomain) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            operationID: context.operationID,
            scope: scope.identity
        )
    }
}

private struct SyntheticImportRecord: Sendable {
    let scope: SettingScope
    let changes: [SettingChange]
}

private actor SyntheticConfigurationPort: ConfigurationPort {
    private var persisted: ConfigSnapshot
    private let active: ConfigSnapshot
    private let definitions: [SettingID: SettingDefinition]
    private let generations: ContextGenerations
    private let context: FrozenContext
    private let scope: SettingScope
    private let now: Date
    private var importRecords: [ArtifactID: SyntheticImportRecord] = [:]
    private var failCommit = false
    private var importPrimaryFailure: Failure?
    private var importCleanupFailure: Failure?
    private var recovery: ConfigurationRecoveryEvidence?

    init(fixture: Fixture) throws {
        persisted = fixture.current
        active = fixture.current
        definitions = [fixture.settingID: try fixture.definition()]
        generations = fixture.generations
        context = fixture.context
        scope = fixture.scope
        now = fixture.now
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        try checkCancellation()
        guard persisted.scope == scope else {
            throw ConfigurationContractFailureForTests.failure(.staleGeneration, context: context, scope: scope)
        }
        return persisted
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        try checkCancellation()
        guard persisted.scope == draft.scope else {
            throw ConfigurationContractFailureForTests.failure(.staleGeneration, context: draft.context, scope: draft.scope)
        }
        let result = try draft.validate(
            against: persisted,
            definitions: definitions,
            expectedRevision: expectedRevision,
            currentGenerations: generations,
            at: now
        )
        guard result.isValid else {
            throw ConfigurationContractFailureForTests.failure(.invalidInput, context: draft.context, scope: draft.scope)
        }
        return try ChangePlan(id: Fixture.uuid(60), validation: result)
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        try checkCancellation()
        try plan.validateForCommit(current: persisted, currentGenerations: generations, at: now)
        guard !failCommit else {
            failCommit = false
            let primary = ConfigurationContractFailureForTests.failure(
                .persistenceFailure,
                domain: .persistence,
                context: plan.validation.context,
                scope: plan.scope
            )
            recovery = try ConfigurationRecoveryEvidence(
                scope: plan.scope,
                lastGoodSnapshotID: persisted.id,
                candidateSnapshotID: plan.proposedSnapshotID,
                primaryFailure: primary,
                effectCertainty: .unavailable
            )
            throw primary
        }

        var values = persisted.settings
        for change in plan.validation.changes {
            guard let definition = definitions[change.identity.id] else {
                throw ConfigurationContractFailureForTests.failure(.invalidInput, context: plan.validation.context, scope: plan.scope)
            }
            switch change.action {
            case .set(let value):
                let updated = ConfigurationSetting(
                    identity: change.identity,
                    value: value,
                    businessOwner: definition.businessOwner
                )
                if let index = values.firstIndex(where: { $0.identity.id == change.identity.id }) {
                    values[index] = updated
                } else {
                    values.append(updated)
                }
            case .reset:
                values.removeAll { $0.identity.id == change.identity.id }
            }
        }
        let committed = try ConfigSnapshot(
            id: plan.proposedSnapshotID,
            scope: plan.scope,
            settings: values,
            compatibilityEntries: persisted.compatibilityEntries
        )
        persisted = committed
        // This fake deliberately does not execute effects. `active` remains the last observed revision.
        return committed
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        try checkCancellation()
        if let primary = importPrimaryFailure {
            importPrimaryFailure = nil
            if let importCleanupFailure {
                recovery = try ConfigurationRecoveryEvidence(
                    scope: scope,
                    lastGoodSnapshotID: persisted.id,
                    candidateSnapshotID: nil,
                    primaryFailure: primary,
                    cleanupFailure: importCleanupFailure,
                    effectCertainty: .unavailable
                )
                self.importCleanupFailure = nil
            }
            throw primary
        }
        let candidate = try ConfigurationImportCandidate(artifact: file, targetScope: scope)
        guard let record = importRecords[file.id] else {
            throw ConfigurationContractFailureForTests.failure(.invalidInput, context: context, scope: scope)
        }
        guard record.scope == scope, persisted.scope == scope else {
            throw ConfigurationContractFailureForTests.failure(.staleGeneration, context: context, scope: scope)
        }
        let draft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: persisted.id,
            context: context,
            changes: record.changes
        )
        let validation = try draft.validate(
            against: persisted,
            definitions: definitions,
            expectedRevision: persisted.id.revision.rawValue,
            currentGenerations: generations,
            at: now
        )
        guard validation.isValid else {
            throw ConfigurationContractFailureForTests.failure(.invalidInput, context: context, scope: scope)
        }
        return try ChangePlan(id: Fixture.uuid(61), validation: validation, importCandidate: candidate)
    }

    func registerImportCandidate(artifactID: ArtifactID, scope: SettingScope, changes: [SettingChange]) {
        importRecords[artifactID] = SyntheticImportRecord(scope: scope, changes: changes)
    }

    func failNextCommit() { failCommit = true }

    func failImport(primary: Failure, cleanup: Failure) {
        importPrimaryFailure = primary
        importCleanupFailure = cleanup
    }

    func persistedSnapshot() -> ConfigSnapshot { persisted }
    func activeSnapshot() -> ConfigSnapshot { active }
    func recoveryEvidence() -> ConfigurationRecoveryEvidence? { recovery }

    private func checkCancellation() throws {
        if Task.isCancelled {
            throw ConfigurationContractFailureForTests.failure(.cancelled, context: context, scope: scope)
        }
    }
}

private enum ConfigurationContractFailureForTests {
    static func failure(
        _ code: FailureCode,
        domain: FailureDomain = .configuration,
        context: FrozenContext,
        scope: SettingScope
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: code == .persistenceFailure ? .committing : .validating,
                retry: .never,
                effectCertainty: code == .cancelled ? .cancelled : .unavailable,
                recoveryAction: .none
            ),
            operationID: context.operationID,
            scope: scope.identity
        )
    }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
