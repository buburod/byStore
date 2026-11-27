import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0013Tests: XCTestCase {
    func testSet037DescriptorMatchesTheAcceptedInertTeamPreferenceContract() throws {
        let descriptors = try M05Settings.configurationDescriptors()
        XCTAssertEqual(descriptors.map(\.id.rawValue), [M05Settings.freeAccountAppIDDeletionSettingID])

        let descriptor = try XCTUnwrap(descriptors.first)
        XCTAssertEqual(descriptor.aliases, [M05Settings.freeAccountAppIDDeletionLegacyAlias])
        XCTAssertEqual(descriptor.valueKind, .boolean)
        XCTAssertEqual(descriptor.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(descriptor.acceptedOverride, .absent)
        XCTAssertEqual(descriptor.effectiveDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(descriptor.definition.allowedValues, [
            SettingValue(boolean: false), SettingValue(boolean: true)
        ])
        XCTAssertEqual(descriptor.businessOwner, .developerPortal)
        XCTAssertEqual(descriptor.writer, .configuration)
        XCTAssertEqual(descriptor.scopes, [.team])
        XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(descriptor.definition.effect, .applyLive)
        XCTAssertEqual(descriptor.definition.transition, .none)
        XCTAssertFalse(descriptor.isSensitive)

        let registry = try M05Settings.configurationRegistry()
        XCTAssertEqual(registry.descriptors, descriptors)
        XCTAssertNil(registry.descriptor(for: try SettingID(M05Settings.deviceRegisteredSettingID)))
    }

    func testSet037AcceptsBothBooleanValuesAtTeamScopeAndProducesLiveNoRestartPlan() throws {
        let fixture = try M05Fixture()
        let schema = try M05Settings.configurationSchema()
        let descriptor = try XCTUnwrap(M05Settings.configurationDescriptors().first)

        for value in [false, true] {
            let currentValue = !value
            let current = try fixture.snapshot(
                revision: value ? 11 : 10,
                settings: [ConfigurationSetting(
                    identity: SettingIdentity(id: descriptor.id, scope: fixture.teamScope),
                    value: SettingValue(boolean: currentValue),
                    businessOwner: .developerPortal
                )]
            )
            let candidate = try fixture.candidate(
                against: current,
                entries: [SettingCandidateEntry(
                    identifier: M05Settings.freeAccountAppIDDeletionLegacyAlias,
                    value: .boolean(value)
                )]
            )
            let validation = try schema.validate(
                candidate,
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: fixture.teamGenerations,
                at: fixture.now
            )
            XCTAssertTrue(validation.isValid)
            let proposed = try XCTUnwrap(validation.proposedSnapshot)
            XCTAssertEqual(proposed.revision.rawValue, current.revision.rawValue + 1)
            XCTAssertEqual(
                proposed.setting(descriptor.id)?.value,
                SettingValue(boolean: value)
            )
            XCTAssertEqual(proposed.setting(descriptor.id)?.businessOwner, .developerPortal)
            XCTAssertEqual(current.setting(descriptor.id)?.value, SettingValue(boolean: currentValue))

            let draft = try fixture.draft(
                against: current,
                change: SettingChange.set(
                    SettingValue(boolean: value),
                    for: SettingIdentity(id: descriptor.id, scope: fixture.teamScope)
                )
            )
            let changeValidation = try draft.validate(
                against: current,
                definitions: [descriptor.id: descriptor.definition],
                expectedRevision: current.revision.rawValue,
                currentGenerations: fixture.teamGenerations,
                at: fixture.now
            )
            let plan = try ChangePlan(id: M05Fixture.uuid(30), validation: changeValidation)
            XCTAssertEqual(plan.validation.affectedOwners, [.developerPortal])
            XCTAssertEqual(plan.validation.effects, [.applyLive])
            XCTAssertEqual(plan.validation.transitions, [.none])
            XCTAssertTrue(plan.requiresExplicitAuthorization)
            XCTAssertEqual(current.revision.rawValue, value ? 11 : 10)
        }
    }

    func testSet037RejectsWrongTypeUnknownDuplicateAliasConflictAndWrongScopeAtomically() throws {
        let fixture = try M05Fixture()
        let schema = try M05Settings.configurationSchema()
        let current = try fixture.snapshot(revision: 20)
        let badCandidates: [[SettingCandidateEntry]] = [
            [try SettingCandidateEntry(
                identifier: M05Settings.freeAccountAppIDDeletionLegacyAlias,
                value: .string("true")
            )],
            [try SettingCandidateEntry(identifier: "SET-998", value: .boolean(true))],
            [
                try SettingCandidateEntry(identifier: "SET-037", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "SET-037", value: .boolean(false))
            ],
            [
                try SettingCandidateEntry(identifier: "SET-037", value: .boolean(true)),
                try SettingCandidateEntry(
                    identifier: M05Settings.freeAccountAppIDDeletionLegacyAlias,
                    value: .boolean(true)
                )
            ]
        ]

        for entries in badCandidates {
            let validation = try schema.validate(
                fixture.candidate(against: current, entries: entries),
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: fixture.teamGenerations,
                at: fixture.now
            )
            XCTAssertFalse(validation.isValid)
            XCTAssertNil(validation.proposedSnapshot)
            XCTAssertTrue(validation.normalizedChanges.isEmpty)
            XCTAssertEqual(current.revision.rawValue, 20)
            XCTAssertTrue(current.settings.isEmpty)
        }

        let globalScope = try SettingScope(installationID: InstallationID(rawValue: M05Fixture.uuid(1)))
        let globalSnapshot = try fixture.snapshot(scope: globalScope, revision: 21)
        let globalCandidate = try fixture.candidate(
            scope: globalScope,
            against: globalSnapshot,
            entries: [SettingCandidateEntry(identifier: "SET-037", value: .boolean(true))]
        )
        let wrongScope = try schema.validate(
            globalCandidate,
            against: globalSnapshot,
            expectedRevision: globalSnapshot.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        XCTAssertFalse(wrongScope.isValid)
        XCTAssertNil(wrongScope.proposedSnapshot)
        XCTAssertEqual(current.revision.rawValue, 20)
    }

    func testSet037ExpiredFrozenCandidateIsRejectedWithoutProposingANewSnapshot() throws {
        let fixture = try M05Fixture()
        let schema = try M05Settings.configurationSchema()
        let current = try fixture.snapshot(revision: 22)
        let context = try FrozenContext(
            operationID: OperationID(rawValue: M05Fixture.uuid(5)),
            scope: fixture.teamScope.identity,
            configurationRevision: current.revision,
            generations: fixture.teamGenerations,
            deadline: OperationDeadline(instant: fixture.now.addingTimeInterval(-1)),
            interactionPolicy: .foreground
        )
        let candidate = try ConfigurationCandidate(
            scope: fixture.teamScope,
            baseSnapshotID: current.id,
            context: context,
            entries: [SettingCandidateEntry(
                identifier: M05Settings.freeAccountAppIDDeletionLegacyAlias,
                value: .boolean(true)
            )]
        )

        XCTAssertThrowsError(try schema.validate(
            candidate,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: fixture.teamGenerations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertEqual(current.revision.rawValue, 22)
        XCTAssertTrue(current.settings.isEmpty)
    }

    func testSet037ProjectionUsesDefaultAndRejectsStaleScopeRevisionAndMalformedRows() throws {
        let fixture = try M05Fixture()
        let empty = try fixture.snapshot(revision: 25)
        let defaultProjection = try M05TeamConfiguration(
            snapshot: empty,
            expectedScope: fixture.teamScope,
            expectedRevision: empty.revision
        )
        XCTAssertFalse(defaultProjection.freeAccountAppIDDeletionCompatibilityValue)
        XCTAssertEqual(defaultProjection.revision, ConfigurationRevision(rawValue: 25))

        let id = try SettingID(M05Settings.freeAccountAppIDDeletionSettingID)
        let enabledSnapshot = try fixture.snapshot(revision: 26, settings: [
            ConfigurationSetting(
                identity: SettingIdentity(id: id, scope: fixture.teamScope),
                value: SettingValue(boolean: true),
                businessOwner: .developerPortal
            )
        ])
        let enabled = try M05TeamConfiguration(
            snapshot: enabledSnapshot,
            expectedScope: fixture.teamScope,
            expectedRevision: enabledSnapshot.revision
        )
        XCTAssertTrue(enabled.freeAccountAppIDDeletionCompatibilityValue)
        XCTAssertFalse(defaultProjection.freeAccountAppIDDeletionCompatibilityValue,
                       "A later saved revision cannot mutate the frozen projection.")

        XCTAssertThrowsError(try M05TeamConfiguration(
            snapshot: enabledSnapshot,
            expectedScope: fixture.teamScope,
            expectedRevision: ConfigurationRevision(rawValue: 27)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let globalScope = try SettingScope(installationID: InstallationID(rawValue: M05Fixture.uuid(1)))
        XCTAssertThrowsError(try M05TeamConfiguration(
            snapshot: enabledSnapshot,
            expectedScope: globalScope,
            expectedRevision: enabledSnapshot.revision
        ))

        let wrongOwner = try fixture.snapshot(scope: fixture.teamScope, revision: 28, settings: [
            ConfigurationSetting(
                identity: SettingIdentity(id: id, scope: fixture.teamScope),
                value: SettingValue(boolean: true),
                businessOwner: .application
            )
        ])
        XCTAssertThrowsError(try M05TeamConfiguration(
            snapshot: wrongOwner,
            expectedScope: fixture.teamScope,
            expectedRevision: wrongOwner.revision
        ))

        let wrongType = try fixture.snapshot(scope: fixture.teamScope, revision: 29, settings: [
            ConfigurationSetting(
                identity: SettingIdentity(id: id, scope: fixture.teamScope),
                value: try SettingValue(string: "true"),
                businessOwner: .developerPortal
            )
        ])
        XCTAssertThrowsError(try M05TeamConfiguration(
            snapshot: wrongType,
            expectedScope: fixture.teamScope,
            expectedRevision: wrongType.revision
        ))
    }

    func testSet037MigrationRequiresExactAliasTypeAndPersistedTeamProvenance() throws {
        let fixture = try M05Fixture()
        let noProvenance = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true)
        )
        let legacyResult = try M05Settings.migrateConfiguration(
            [noProvenance],
            sourceSchema: .unversionedUserDefaults,
            teamScope: fixture.teamScope
        )
        XCTAssertTrue(legacyResult.settings.isEmpty)
        XCTAssertEqual(legacyResult.unconsumedLegacyEntries, [noProvenance],
                       "The installation-scoped flag is not assigned to the requested team.")

        let provenance = try M05LegacyScopeProvenance(scope: fixture.teamScope.identity)
        let scopedEntry = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: provenance
        )
        let migrated = try M05Settings.migrateConfiguration(
            [scopedEntry],
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        )
        XCTAssertEqual(migrated.migratedSettingIDs.map(\.rawValue), ["SET-037"])
        XCTAssertTrue(migrated.unconsumedLegacyEntries.isEmpty)
        XCTAssertEqual(migrated.settings.first?.identity.scope, fixture.teamScope)
        XCTAssertEqual(migrated.settings.first?.value, SettingValue(boolean: true))
        XCTAssertEqual(migrated.settings.first?.businessOwner, .developerPortal)

        let wrongType = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: try SettingValue(string: "true")
        )
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            [wrongType],
            sourceSchema: .unversionedUserDefaults,
            teamScope: fixture.teamScope
        ))

        let otherTeam = try fixture.otherTeamScope()
        let mismatchedScopeEntry = try M05LegacySettingEntry(
            key: "SET-037",
            value: SettingValue(boolean: false),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: otherTeam.identity)
        )
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            [mismatchedScopeEntry],
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let otherAccountScope = try SettingScope(
            installationID: fixture.teamScope.identity.installationID,
            accountID: AccountID(rawValue: M05Fixture.uuid(12)),
            teamID: fixture.teamScope.identity.teamID
        )
        let mismatchedAccountEntry = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: otherAccountScope.identity)
        )
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            [mismatchedAccountEntry],
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            [scopedEntry],
            sourceSchema: .version(SettingSchema.v1Version + 1),
            teamScope: fixture.teamScope
        ))
    }

    func testSet037PreferenceMigrationUsesStableTeamIdentityAcrossGenerationChanges() throws {
        let fixture = try M05Fixture()
        let entryWithoutGenerationMetadata = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: fixture.teamScope.identity)
        )
        let entryWithPriorAccountGeneration = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(
                scope: fixture.teamScope.identity,
                accountGeneration: AccountGeneration(rawValue: 0),
                teamGeneration: fixture.teamGenerations.team
            )
        )
        let entryWithPriorTeamGeneration = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(
                scope: fixture.teamScope.identity,
                accountGeneration: fixture.teamGenerations.account,
                teamGeneration: TeamGeneration(rawValue: 0)
            )
        )

        for entry in [
            entryWithoutGenerationMetadata,
            entryWithPriorAccountGeneration,
            entryWithPriorTeamGeneration
        ] {
            let result = try M05Settings.migrateConfiguration(
                [entry],
                sourceSchema: .version(SettingSchema.v1Version),
                teamScope: fixture.teamScope
            )
            XCTAssertEqual(result.settings.first?.identity.scope, fixture.teamScope)
            XCTAssertEqual(result.settings.first?.value, SettingValue(boolean: true))
            XCTAssertTrue(result.unconsumedLegacyEntries.isEmpty)
        }
    }

    func testSet037HasNoDeletionActionAndItsTrueValueRemainsAnInertCompatibilityProjection() throws {
        let fixture = try M05Fixture()
        let snapshot = try fixture.snapshot(revision: 35, settings: [
            ConfigurationSetting(
                identity: SettingIdentity(
                    id: try SettingID(M05Settings.freeAccountAppIDDeletionSettingID),
                    scope: fixture.teamScope
                ),
                value: SettingValue(boolean: true),
                businessOwner: .developerPortal
            )
        ])
        let projection = try M05TeamConfiguration(
            snapshot: snapshot,
            expectedScope: fixture.teamScope,
            expectedRevision: snapshot.revision
        )

        XCTAssertTrue(projection.freeAccountAppIDDeletionCompatibilityValue)
        XCTAssertEqual(try M05Settings.configurationDescriptors().first?.definition.effect, .applyLive)
        XCTAssertEqual(
            try M05Settings.configurationDescriptors().first?.definition.transition,
            ConfigurationTransitionRequirement.none
        )
        XCTAssertEqual(try M05Settings.ownerStateDescriptors().map(\.id.rawValue), ["SET-063"])
        XCTAssertFalse(String(describing: projection).contains("true"))
        XCTAssertFalse(String(reflecting: projection).contains("true"))
        // No M05 delete command or active business consumer is represented by this Domain contract.
    }

    func testSet063IsOwnerOnlyTeamDeviceStateAndNeverAConfigurationPreference() throws {
        let fixture = try M05Fixture()
        let ownerDescriptors = try M05Settings.ownerStateDescriptors()
        let descriptor = try XCTUnwrap(ownerDescriptors.first)
        XCTAssertEqual(descriptor.id.rawValue, "SET-063")
        XCTAssertEqual(descriptor.alias, "isDeviceRegistered")
        XCTAssertEqual(descriptor.valueKind, .boolean)
        XCTAssertEqual(descriptor.defaultValue, .value(SettingValue(boolean: false)))
        XCTAssertEqual(descriptor.owner, .developerPortal)
        XCTAssertEqual(descriptor.writer, .developerPortal)
        XCTAssertEqual(descriptor.scope, .teamAndDevice)
        XCTAssertEqual(descriptor.storage, "M05 team/device owner database")
        XCTAssertEqual(descriptor.migration, .ownerReconstruction)
        XCTAssertEqual(descriptor.effect, .ownerManaged)
        XCTAssertEqual(descriptor.transition, .none)
        XCTAssertFalse(descriptor.isDerivedReadOnly)

        let registry = try M05Settings.configurationRegistry()
        XCTAssertNil(registry.descriptor(for: descriptor.id))
        XCTAssertEqual(registry.descriptors.map(\.id.rawValue), ["SET-037"])

        let state = M05DeviceRegistrationState(context: fixture.registrationContext)
        XCTAssertFalse(state.cachedRegistrationHint)
        XCTAssertTrue(state.requiresCurrentRegistrationRevalidation)
        XCTAssertEqual(state.context, fixture.registrationContext)
        XCTAssertEqual(state.schemaVersion, M05DeviceRegistrationState.currentSchemaVersion)
        XCTAssertNoThrow(try state.validateBinding(against: fixture.registrationContext))
    }

    func testSet063RejectsWrongScopeAndStaleAccountTeamOrDeviceGeneration() throws {
        let fixture = try M05Fixture()
        let baseline = M05DeviceRegistrationState(
            context: fixture.registrationContext,
            cachedRegistrationHint: true
        )
        XCTAssertTrue(baseline.requiresCurrentRegistrationRevalidation)

        let wrongTeam = try fixture.otherRegistrationContext(teamByte: 5, deviceByte: 2)
        let wrongDevice = try fixture.otherRegistrationContext(teamByte: 4, deviceByte: 6)
        let staleAccount = try fixture.registrationContext(
            accountGeneration: AccountGeneration(rawValue: 2)
        )
        let staleTeam = try fixture.registrationContext(teamGeneration: TeamGeneration(rawValue: 2))
        let staleDevice = try fixture.registrationContext(deviceGeneration: DeviceGeneration(rawValue: 2))

        for context in [wrongTeam, wrongDevice, staleAccount, staleTeam, staleDevice] {
            XCTAssertThrowsError(try baseline.validateBinding(against: context)) {
                XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            }
        }

        let installationOnly = try Scope(installationID: InstallationID(rawValue: M05Fixture.uuid(1)))
        XCTAssertThrowsError(try M05RegistrationContext(
            scope: installationOnly,
            accountGeneration: AccountGeneration(rawValue: 1),
            teamGeneration: TeamGeneration(rawValue: 1),
            deviceGeneration: DeviceGeneration(rawValue: 1)
        ))
    }

    func testSet063LegacyFlagIsReconstructedFalseWithoutIdentityProvenance() throws {
        let fixture = try M05Fixture()
        for cachedValue in [false, true] {
            let entry = try M05LegacySettingEntry(
                key: M05Settings.deviceRegisteredLegacyAlias,
                value: SettingValue(boolean: cachedValue)
            )
            let result = try M05Settings.migrateOwnerState(
                [entry],
                sourceSchema: .unversionedUserDefaults,
                currentContext: fixture.registrationContext
            )

            XCTAssertFalse(result.deviceRegistrationState.cachedRegistrationHint)
            XCTAssertTrue(result.deviceRegistrationState.requiresCurrentRegistrationRevalidation)
            XCTAssertEqual(result.unconsumedLegacyEntries, [entry])
            XCTAssertEqual(result.reconstructedSettingIDs.map(\.rawValue), ["SET-063"])
        }

        let malformed = try M05LegacySettingEntry(
            key: M05Settings.deviceRegisteredLegacyAlias,
            value: try SettingValue(string: "true")
        )
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            [malformed],
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        ))
    }

    func testSet063ConsumesOnlyMatchingOwnerV1IdentityAndStillRequiresRevalidation() throws {
        let fixture = try M05Fixture()
        let provenance = try M05LegacyScopeProvenance(
            scope: fixture.registrationContext.scope,
            accountGeneration: fixture.registrationContext.accountGeneration,
            teamGeneration: fixture.registrationContext.teamGeneration,
            deviceGeneration: fixture.registrationContext.deviceGeneration
        )
        let entry = try M05LegacySettingEntry(
            key: M05Settings.deviceRegisteredLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: provenance
        )
        let result = try M05Settings.migrateOwnerState(
            [entry],
            sourceSchema: .version(M05DeviceRegistrationState.currentSchemaVersion),
            currentContext: fixture.registrationContext
        )
        XCTAssertTrue(result.deviceRegistrationState.cachedRegistrationHint)
        XCTAssertTrue(result.deviceRegistrationState.requiresCurrentRegistrationRevalidation)
        XCTAssertTrue(result.unconsumedLegacyEntries.isEmpty)

        let otherContext = try fixture.otherRegistrationContext(teamByte: 9, deviceByte: 2)
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            [entry],
            sourceSchema: .version(M05DeviceRegistrationState.currentSchemaVersion),
            currentContext: otherContext
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let staleGeneration = try M05LegacyScopeProvenance(
            scope: fixture.registrationContext.scope,
            accountGeneration: AccountGeneration(rawValue: 10),
            teamGeneration: fixture.registrationContext.teamGeneration,
            deviceGeneration: fixture.registrationContext.deviceGeneration
        )
        let staleEntry = try M05LegacySettingEntry(
            key: "SET-063",
            value: SettingValue(boolean: true),
            sourceScopeProvenance: staleGeneration
        )
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            [staleEntry],
            sourceSchema: .version(M05DeviceRegistrationState.currentSchemaVersion),
            currentContext: fixture.registrationContext
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testMigrationsAreDeterministicAcrossOriginalReversedAndShuffledInputOrders() throws {
        let fixture = try M05Fixture()
        let scopedEntry = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: false),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: fixture.teamScope.identity)
        )
        let unknownA = try M05LegacySettingEntry(
            key: "legacy-z",
            value: try SettingValue(string: "opaque-z"),
            sourceScopeProvenance: M05LegacyScopeProvenance(
                scope: fixture.teamScope.identity,
                accountGeneration: fixture.teamGenerations.account,
                teamGeneration: fixture.teamGenerations.team
            )
        )
        let unknownB = try M05LegacySettingEntry(
            key: "legacy-a",
            value: SettingValue(boolean: true)
        )
        let unknownC = try M05LegacySettingEntry(
            key: "legacy-m",
            value: try SettingValue(string: "opaque-m"),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: fixture.teamScope.identity)
        )
        let entries = [scopedEntry, unknownA, unknownB, unknownC]
        let permutations = [
            entries,
            Array(entries.reversed()),
            [entries[2], entries[0], entries[3], entries[1]]
        ]
        let configResults = try permutations.map {
            try M05Settings.migrateConfiguration(
                $0,
                sourceSchema: .version(SettingSchema.v1Version),
                teamScope: fixture.teamScope
            )
        }
        XCTAssertEqual(configResults[0], configResults[1])
        XCTAssertEqual(configResults[0], configResults[2])
        XCTAssertEqual(configResults[0].unconsumedLegacyKeys, ["legacy-a", "legacy-m", "legacy-z"])

        let ownerProvenance = try M05LegacyScopeProvenance(
            scope: fixture.registrationContext.scope,
            accountGeneration: fixture.registrationContext.accountGeneration,
            teamGeneration: fixture.registrationContext.teamGeneration,
            deviceGeneration: fixture.registrationContext.deviceGeneration
        )
        let ownerEntries = [
            try M05LegacySettingEntry(
                key: M05Settings.deviceRegisteredLegacyAlias,
                value: SettingValue(boolean: true),
                sourceScopeProvenance: ownerProvenance
            ),
            unknownA,
            unknownB,
            unknownC
        ]
        let ownerPermutations = [
            ownerEntries,
            Array(ownerEntries.reversed()),
            [ownerEntries[3], ownerEntries[1], ownerEntries[0], ownerEntries[2]]
        ]
        let ownerResults = try ownerPermutations.map {
            try M05Settings.migrateOwnerState(
                $0,
                sourceSchema: .version(M05DeviceRegistrationState.currentSchemaVersion),
                currentContext: fixture.registrationContext
            )
        }
        XCTAssertEqual(ownerResults[0], ownerResults[1])
        XCTAssertEqual(ownerResults[0], ownerResults[2])
    }

    func testMigrationsRejectDuplicateKeysAliasConflictsAndUnsupportedVersions() throws {
        let fixture = try M05Fixture()
        let byAlias = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: fixture.teamScope.identity)
        )
        let byID = try M05LegacySettingEntry(
            key: "SET-037",
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: fixture.teamScope.identity)
        )
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            [byAlias, byID],
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        ))
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            [byAlias, byAlias],
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        ))

        let ownerAlias = try M05LegacySettingEntry(
            key: M05Settings.deviceRegisteredLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(
                scope: fixture.registrationContext.scope,
                accountGeneration: fixture.registrationContext.accountGeneration,
                teamGeneration: fixture.registrationContext.teamGeneration,
                deviceGeneration: fixture.registrationContext.deviceGeneration
            )
        )
        let ownerID = try M05LegacySettingEntry(
            key: "SET-063",
            value: SettingValue(boolean: false),
            sourceScopeProvenance: ownerAlias.sourceScopeProvenance
        )
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            [ownerAlias, ownerID],
            sourceSchema: .version(M05DeviceRegistrationState.currentSchemaVersion),
            currentContext: fixture.registrationContext
        ))
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            [ownerAlias],
            sourceSchema: .version(M05DeviceRegistrationState.currentSchemaVersion + 1),
            currentContext: fixture.registrationContext
        ))
    }

    func testCompatibilityEntriesRespectCountValueAndAggregateByteBounds() throws {
        let fixture = try M05Fixture()
        let countLimitEntries = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M05LegacySettingEntry(key: String(format: "unknown-%03d", index), value: SettingValue(boolean: false))
        }
        let atCountLimit = try M05Settings.migrateConfiguration(
            countLimitEntries,
            sourceSchema: .unversionedUserDefaults,
            teamScope: fixture.teamScope
        )
        XCTAssertEqual(atCountLimit.unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)

        let overCount = try M05LegacySettingEntry(key: "last-unknown", value: SettingValue(boolean: false))
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            countLimitEntries + [overCount],
            sourceSchema: .unversionedUserDefaults,
            teamScope: fixture.teamScope
        ))

        let exactBytes = try (0..<16).map { index in
            try M05LegacySettingEntry(
                key: String(format: "u%03d", index),
                value: SettingValue(string: String(repeating: "x", count: 4_092))
            )
        }
        let exactByteResult = try M05Settings.migrateConfiguration(
            exactBytes,
            sourceSchema: .unversionedUserDefaults,
            teamScope: fixture.teamScope
        )
        XCTAssertEqual(
            exactByteResult.unconsumedLegacyEntries.reduce(0) { $0 + $1.key.utf8.count + $1.value.boundedUTF8ByteCount },
            65_536
        )

        var overByteEntries = exactBytes
        overByteEntries[0] = try M05LegacySettingEntry(
            key: exactBytes[0].key,
            value: SettingValue(string: String(repeating: "x", count: 4_093))
        )
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            overByteEntries,
            sourceSchema: .unversionedUserDefaults,
            teamScope: fixture.teamScope
        ))

        XCTAssertThrowsError(try M05LegacySettingEntry(
            key: String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes + 1),
            value: SettingValue(boolean: false)
        ))
        XCTAssertThrowsError(try SettingValue(string: String(repeating: "x", count: SettingValue.maximumStringBytes + 1)))
    }

    func testOwnerStateMigrationEnforcesCountAndAggregateByteLimits() throws {
        let fixture = try M05Fixture()
        let atCountLimit = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M05LegacySettingEntry(key: String(format: "owner-unknown-%03d", index), value: SettingValue(boolean: false))
        }
        let acceptedCount = try M05Settings.migrateOwnerState(
            atCountLimit,
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        )
        XCTAssertEqual(acceptedCount.unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)

        let overCountEntry = try M05LegacySettingEntry(key: "owner-unknown-over", value: SettingValue(boolean: false))
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            atCountLimit + [overCountEntry],
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        ))

        let exactBytes = try (0..<16).map { index in
            try M05LegacySettingEntry(
                key: String(format: "o%03d", index),
                value: SettingValue(string: String(repeating: "y", count: 4_092))
            )
        }
        let acceptedBytes = try M05Settings.migrateOwnerState(
            exactBytes,
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        )
        XCTAssertEqual(
            acceptedBytes.unconsumedLegacyEntries.reduce(0) { $0 + $1.key.utf8.count + $1.value.boundedUTF8ByteCount },
            ConfigSnapshot.maximumCompatibilityBytes
        )

        var overBytes = exactBytes
        overBytes[0] = try M05LegacySettingEntry(
            key: exactBytes[0].key,
            value: SettingValue(string: String(repeating: "y", count: 4_093))
        )
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            overBytes,
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        ))
    }

    func testRetainedProvenanceIdentifiersAndMetadataShareTheCompatibilityBudget() throws {
        let fixture = try M05Fixture()
        let maximumTeamIdentifier = String(
            repeating: "T",
            count: ConfigurationCompatibilityEntry.maximumKeyBytes
        )
        let maximumScope = try Scope(
            installationID: fixture.teamScope.identity.installationID,
            accountID: fixture.teamScope.identity.accountID,
            teamID: AppleTeamID(rawValue: maximumTeamIdentifier)
        )
        _ = try M05LegacyScopeProvenance(scope: maximumScope)

        let oversizedScope = try Scope(
            installationID: fixture.teamScope.identity.installationID,
            accountID: fixture.teamScope.identity.accountID,
            teamID: AppleTeamID(rawValue: maximumTeamIdentifier + "T")
        )
        XCTAssertThrowsError(try M05LegacyScopeProvenance(scope: oversizedScope)) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }

        let provenance = try M05LegacyScopeProvenance(
            scope: fixture.teamScope.identity,
            accountGeneration: fixture.teamGenerations.account,
            teamGeneration: fixture.teamGenerations.team
        )
        let accountID = try XCTUnwrap(fixture.teamScope.identity.accountID)
        let teamID = try XCTUnwrap(fixture.teamScope.identity.teamID)
        let metadataBytes = fixture.teamScope.identity.installationID.rawValue.uuidString.utf8.count
            + accountID.rawValue.uuidString.utf8.count
            + teamID.rawValue.utf8.count
            + MemoryLayout<UInt64>.size * 2
        let keys = (0..<16).map { String(format: "p%03d", $0) }
        let perEntryOverhead = keys[0].utf8.count + metadataBytes
        let valueBytes = ConfigSnapshot.maximumCompatibilityBytes - keys.count * perEntryOverhead
        let baseValueLength = valueBytes / keys.count
        let remainder = valueBytes % keys.count
        let exactBudgetEntries = try keys.enumerated().map { index, key in
            try M05LegacySettingEntry(
                key: key,
                value: SettingValue(string: String(
                    repeating: "v",
                    count: baseValueLength + (index == 0 ? remainder : 0)
                )),
                sourceScopeProvenance: provenance
            )
        }
        XCTAssertEqual(keys.count * perEntryOverhead + valueBytes, ConfigSnapshot.maximumCompatibilityBytes)

        let exactBudget = try M05Settings.migrateConfiguration(
            exactBudgetEntries,
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        )
        XCTAssertEqual(exactBudget.unconsumedLegacyEntries.count, keys.count)

        var overBudgetEntries = exactBudgetEntries
        let first = exactBudgetEntries[0]
        let firstValue = try XCTUnwrap(first.value.stringValue)
        overBudgetEntries[0] = try M05LegacySettingEntry(
            key: first.key,
            value: SettingValue(string: firstValue + "v"),
            sourceScopeProvenance: provenance
        )
        XCTAssertThrowsError(try M05Settings.migrateConfiguration(
            overBudgetEntries,
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        )) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }

        let ownerProvenance = try M05LegacyScopeProvenance(
            scope: fixture.registrationContext.scope,
            accountGeneration: fixture.registrationContext.accountGeneration,
            teamGeneration: fixture.registrationContext.teamGeneration,
            deviceGeneration: fixture.registrationContext.deviceGeneration
        )
        let ownerScope = fixture.registrationContext.scope
        let ownerAccountID = try XCTUnwrap(ownerScope.accountID)
        let ownerTeamID = try XCTUnwrap(ownerScope.teamID)
        let ownerDeviceID = try XCTUnwrap(ownerScope.deviceID)
        let ownerMetadataBytes = ownerScope.installationID.rawValue.uuidString.utf8.count
            + ownerAccountID.rawValue.uuidString.utf8.count
            + ownerTeamID.rawValue.utf8.count
            + ownerDeviceID.rawValue.uuidString.utf8.count
            + MemoryLayout<UInt64>.size * 3
        let ownerKeys = (0..<16).map { String(format: "d%03d", $0) }
        let ownerOverhead = ownerKeys[0].utf8.count + ownerMetadataBytes
        let ownerValueBytes = ConfigSnapshot.maximumCompatibilityBytes - ownerKeys.count * ownerOverhead
        let ownerBaseValueLength = ownerValueBytes / ownerKeys.count
        let ownerRemainder = ownerValueBytes % ownerKeys.count
        let exactOwnerEntries = try ownerKeys.enumerated().map { index, key in
            try M05LegacySettingEntry(
                key: key,
                value: SettingValue(string: String(
                    repeating: "d",
                    count: ownerBaseValueLength + (index == 0 ? ownerRemainder : 0)
                )),
                sourceScopeProvenance: ownerProvenance
            )
        }
        XCTAssertEqual(
            ownerKeys.count * ownerOverhead + ownerValueBytes,
            ConfigSnapshot.maximumCompatibilityBytes
        )
        let exactOwnerBudget = try M05Settings.migrateOwnerState(
            exactOwnerEntries,
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        )
        XCTAssertEqual(exactOwnerBudget.unconsumedLegacyEntries.count, ownerKeys.count)

        var overOwnerBudgetEntries = exactOwnerEntries
        let firstOwnerEntry = exactOwnerEntries[0]
        let firstOwnerValue = try XCTUnwrap(firstOwnerEntry.value.stringValue)
        overOwnerBudgetEntries[0] = try M05LegacySettingEntry(
            key: firstOwnerEntry.key,
            value: SettingValue(string: firstOwnerValue + "d"),
            sourceScopeProvenance: ownerProvenance
        )
        XCTAssertThrowsError(try M05Settings.migrateOwnerState(
            overOwnerBudgetEntries,
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        )) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }

        let mixedProvenanceEntries = try [
            M05LegacySettingEntry(key: "no-provenance", value: SettingValue(boolean: false)),
            M05LegacySettingEntry(
                key: "with-provenance",
                value: SettingValue(boolean: false),
                sourceScopeProvenance: provenance
            )
        ]
        let mixedResult = try M05Settings.migrateConfiguration(
            mixedProvenanceEntries,
            sourceSchema: .version(SettingSchema.v1Version),
            teamScope: fixture.teamScope
        )
        XCTAssertEqual(mixedResult.unconsumedLegacyEntries.count, 2)
    }

    func testActualMigrationFailuresUseRedactedPublicDiagnosticRepresentations() throws {
        let accountID = AccountID(rawValue: M05Fixture.uuid(211))
        let deviceID = DeviceID(rawValue: M05Fixture.uuid(212))
        let teamSentinel = "PRIVATE-TEAM-SCOPE-9A7C"
        let valueSentinel = "PRIVATE-LEGACY-VALUE-41D2"
        let keySentinel = "PRIVATE-UNKNOWN-KEY-83BF"
        let teamScope = try SettingScope(
            installationID: InstallationID(rawValue: M05Fixture.uuid(210)),
            accountID: accountID,
            teamID: AppleTeamID(rawValue: teamSentinel)
        )
        let ownerContext = try M05RegistrationContext(
            scope: Scope(
                installationID: teamScope.identity.installationID,
                accountID: accountID,
                teamID: teamScope.identity.teamID,
                deviceID: deviceID
            ),
            accountGeneration: AccountGeneration(rawValue: 5),
            teamGeneration: TeamGeneration(rawValue: 7),
            deviceGeneration: DeviceGeneration(rawValue: 9)
        )
        let privateIdentifiers = [accountID.rawValue.uuidString, teamSentinel, deviceID.rawValue.uuidString]

        func assertRedactedFailure(
            _ expectedCode: FailureCode,
            sentinels: [String] = [],
            operation: () throws -> Void,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            var captured: Error?
            XCTAssertThrowsError(try operation(), file: file, line: line) { captured = $0 }
            guard let captured, let failure = captured as? Failure else {
                XCTFail("Expected typed Failure", file: file, line: line)
                return
            }
            XCTAssertEqual(failure.code, expectedCode, file: file, line: line)
            let diagnostics = [
                String(describing: failure),
                String(reflecting: failure),
                String(describing: captured),
                String(reflecting: captured)
            ]
            for diagnostic in diagnostics {
                for sentinel in privateIdentifiers + sentinels {
                    XCTAssertFalse(diagnostic.contains(sentinel), "Leaked \(sentinel)", file: file, line: line)
                }
            }
        }

        let wrongTeamScope = try Scope(
            installationID: teamScope.identity.installationID,
            accountID: accountID,
            teamID: AppleTeamID(rawValue: "PRIVATE-OTHER-TEAM-55C1")
        )
        let wrongTeamEntry = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(scope: wrongTeamScope)
        )
        assertRedactedFailure(.staleGeneration, sentinels: ["PRIVATE-OTHER-TEAM-55C1"], operation: {
            _ = try M05Settings.migrateConfiguration(
                [wrongTeamEntry], sourceSchema: .version(SettingSchema.v1Version), teamScope: teamScope
            )
        })

        let oversizedTeamSentinel = "PRIVATE-TEAM-PROVENANCE-" + String(
            repeating: "T",
            count: M05LegacyScopeProvenance.maximumIdentifierBytes
        )
        let oversizedProvenanceScope = try Scope(
            installationID: teamScope.identity.installationID,
            accountID: accountID,
            teamID: AppleTeamID(rawValue: oversizedTeamSentinel)
        )
        assertRedactedFailure(.invalidInput, sentinels: [oversizedTeamSentinel], operation: {
            _ = try M05LegacyScopeProvenance(scope: oversizedProvenanceScope)
        })

        let wrongDeviceScope = try Scope(
            installationID: ownerContext.scope.installationID,
            accountID: accountID,
            teamID: ownerContext.scope.teamID,
            deviceID: DeviceID(rawValue: M05Fixture.uuid(213))
        )
        let wrongDeviceEntry = try M05LegacySettingEntry(
            key: M05Settings.deviceRegisteredLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: M05LegacyScopeProvenance(
                scope: wrongDeviceScope,
                accountGeneration: ownerContext.accountGeneration,
                teamGeneration: ownerContext.teamGeneration,
                deviceGeneration: ownerContext.deviceGeneration
            )
        )
        assertRedactedFailure(.staleGeneration, operation: {
            _ = try M05Settings.migrateOwnerState(
                [wrongDeviceEntry], sourceSchema: .version(1), currentContext: ownerContext
            )
        })

        for generations in [
            (AccountGeneration(rawValue: 4), ownerContext.teamGeneration, ownerContext.deviceGeneration),
            (ownerContext.accountGeneration, TeamGeneration(rawValue: 6), ownerContext.deviceGeneration)
        ] {
            let staleProvenance = try M05LegacyScopeProvenance(
                scope: ownerContext.scope,
                accountGeneration: generations.0,
                teamGeneration: generations.1,
                deviceGeneration: generations.2
            )
            let staleEntry = try M05LegacySettingEntry(
                key: M05Settings.deviceRegisteredLegacyAlias,
                value: SettingValue(boolean: true),
                sourceScopeProvenance: staleProvenance
            )
            assertRedactedFailure(.staleGeneration, operation: {
                _ = try M05Settings.migrateOwnerState(
                    [staleEntry], sourceSchema: .version(1), currentContext: ownerContext
                )
            })
        }

        let invalidValueEntry = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(string: valueSentinel)
        )
        assertRedactedFailure(.invalidInput, sentinels: [valueSentinel], operation: {
            _ = try M05Settings.migrateConfiguration(
                [invalidValueEntry], sourceSchema: .unversionedUserDefaults, teamScope: teamScope
            )
        })

        let alias = try M05LegacySettingEntry(
            key: M05Settings.freeAccountAppIDDeletionLegacyAlias,
            value: SettingValue(boolean: true)
        )
        let canonical = try M05LegacySettingEntry(key: "SET-037", value: SettingValue(boolean: false))
        assertRedactedFailure(.invalidInput, operation: {
            _ = try M05Settings.migrateConfiguration(
                [alias, canonical], sourceSchema: .unversionedUserDefaults, teamScope: teamScope
            )
        })

        assertRedactedFailure(.invalidInput, sentinels: [keySentinel], operation: {
            _ = try M05LegacySettingEntry(
                key: keySentinel + String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes),
                value: SettingValue(boolean: false)
            )
        })

        assertRedactedFailure(.invalidInput, sentinels: [valueSentinel], operation: {
            _ = try SettingValue(string: valueSentinel + String(
                repeating: "v",
                count: SettingValue.maximumStringBytes
            ))
        })

        let oversizedAggregate = try (0..<17).map { index in
            try M05LegacySettingEntry(
                key: "\(keySentinel)-\(index)",
                value: SettingValue(string: valueSentinel + String(
                    repeating: "x",
                    count: SettingValue.maximumStringBytes - valueSentinel.utf8.count
                ))
            )
        }
        assertRedactedFailure(.invalidInput, sentinels: [keySentinel, valueSentinel], operation: {
            _ = try M05Settings.migrateConfiguration(
                oversizedAggregate, sourceSchema: .unversionedUserDefaults, teamScope: teamScope
            )
        })
    }

    func testUnknownEntriesRemainInertAndMigrationDiagnosticsAreRedacted() throws {
        let fixture = try M05Fixture()
        let sentinelKey = "private-account-id"
        let sentinelValue = try SettingValue(string: "secret-registration-value")
        let unknown = try M05LegacySettingEntry(key: sentinelKey, value: sentinelValue)
        let migrated = try M05Settings.migrateOwnerState(
            [unknown],
            sourceSchema: .unversionedUserDefaults,
            currentContext: fixture.registrationContext
        )
        XCTAssertEqual(migrated.unconsumedLegacyEntries, [unknown])
        XCTAssertFalse(migrated.deviceRegistrationState.cachedRegistrationHint)

        for diagnostic in [
            String(describing: unknown),
            String(reflecting: unknown),
            String(describing: migrated),
            String(reflecting: migrated),
            String(describing: migrated.deviceRegistrationState),
            String(reflecting: migrated.deviceRegistrationState),
            String(describing: fixture.registrationContext),
            String(reflecting: fixture.registrationContext)
        ] {
            XCTAssertFalse(diagnostic.contains(sentinelKey))
            XCTAssertFalse(diagnostic.contains("secret-registration-value"))
            XCTAssertFalse(diagnostic.contains(fixture.teamID))
            XCTAssertFalse(diagnostic.contains(fixture.deviceID.uuidString))
        }

        requireM05Sendable(M05LegacyScopeProvenance.self)
        requireM05Sendable(M05LegacySettingEntry.self)
        requireM05Sendable(M05ConfigurationMigration.self)
        requireM05Sendable(M05TeamConfiguration.self)
        requireM05Sendable(M05OwnerStateSettingDescriptor.self)
        requireM05Sendable(M05RegistrationContext.self)
        requireM05Sendable(M05DeviceRegistrationState.self)
        requireM05Sendable(M05OwnerStateMigration.self)
    }
}

private struct M05Fixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let teamID = "TEAM-EXAMPLE"
    let deviceID = Self.uuid(9)
    let teamScope: SettingScope
    let otherTeam: SettingScope
    let registrationContext: M05RegistrationContext
    let teamGenerations = ContextGenerations(
        account: AccountGeneration(rawValue: 1),
        team: TeamGeneration(rawValue: 1)
    )

    init() throws {
        teamScope = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(2)),
            teamID: AppleTeamID(rawValue: teamID)
        )
        otherTeam = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(2)),
            teamID: AppleTeamID(rawValue: "OTHER-TEAM")
        )
        registrationContext = try M05RegistrationContext(
            scope: Scope(
                installationID: InstallationID(rawValue: Self.uuid(1)),
                accountID: AccountID(rawValue: Self.uuid(2)),
                teamID: AppleTeamID(rawValue: teamID),
                deviceID: DeviceID(rawValue: deviceID)
            ),
            accountGeneration: AccountGeneration(rawValue: 1),
            teamGeneration: TeamGeneration(rawValue: 1),
            deviceGeneration: DeviceGeneration(rawValue: 1)
        )
    }

    func snapshot(
        scope: SettingScope? = nil,
        revision: UInt64,
        schemaVersion: UInt32 = SettingSchema.v1Version,
        settings: [ConfigurationSetting] = []
    ) throws -> ConfigSnapshot {
        let selectedScope = scope ?? teamScope
        return try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: selectedScope.identity,
                schemaVersion: schemaVersion,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: selectedScope,
            settings: settings
        )
    }

    func candidate(
        scope: SettingScope? = nil,
        against snapshot: ConfigSnapshot,
        entries: [SettingCandidateEntry]
    ) throws -> ConfigurationCandidate {
        let selectedScope = scope ?? snapshot.scope
        let generations = selectedScope.kind == .team ? teamGenerations : ContextGenerations()
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: selectedScope.identity,
            configurationRevision: snapshot.revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(60)),
            interactionPolicy: .foreground
        )
        return try ConfigurationCandidate(
            scope: selectedScope,
            baseSnapshotID: snapshot.id,
            context: context,
            entries: entries
        )
    }

    func draft(against snapshot: ConfigSnapshot, change: SettingChange) throws -> ConfigDraft {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(4)),
            scope: snapshot.scope.identity,
            configurationRevision: snapshot.revision,
            generations: teamGenerations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(60)),
            interactionPolicy: .foreground
        )
        return try ConfigDraft(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: context,
            changes: [change]
        )
    }

    func otherTeamScope() throws -> SettingScope {
        try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(2)),
            teamID: AppleTeamID(rawValue: "OTHER-TEAM")
        )
    }

    func registrationContext(
        accountGeneration: AccountGeneration? = nil,
        teamGeneration: TeamGeneration? = nil,
        deviceGeneration: DeviceGeneration? = nil
    ) throws -> M05RegistrationContext {
        try M05RegistrationContext(
            scope: registrationContext.scope,
            accountGeneration: accountGeneration ?? registrationContext.accountGeneration,
            teamGeneration: teamGeneration ?? registrationContext.teamGeneration,
            deviceGeneration: deviceGeneration ?? registrationContext.deviceGeneration
        )
    }

    func otherRegistrationContext(teamByte: UInt8, deviceByte: UInt8) throws -> M05RegistrationContext {
        try M05RegistrationContext(
            scope: Scope(
                installationID: InstallationID(rawValue: Self.uuid(1)),
                accountID: AccountID(rawValue: Self.uuid(2)),
                teamID: AppleTeamID(rawValue: "TEAM-\(teamByte)"),
                deviceID: DeviceID(rawValue: Self.uuid(deviceByte))
            ),
            accountGeneration: registrationContext.accountGeneration,
            teamGeneration: registrationContext.teamGeneration,
            deviceGeneration: registrationContext.deviceGeneration
        )
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private func requireM05Sendable<T: Sendable>(_ type: T.Type) {}
