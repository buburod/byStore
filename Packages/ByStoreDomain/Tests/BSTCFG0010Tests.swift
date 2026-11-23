import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0010Tests: XCTestCase {
    func testRegistryContainsOnlyTheFiveM02WrittenM11Preferences() throws {
        let descriptors = try M11Settings.configurationDescriptors()
        let registry = try M11Settings.configurationRegistry()
        XCTAssertEqual(registry.descriptors, descriptors.sorted { $0.id.rawValue < $1.id.rawValue })
        XCTAssertEqual(Set(descriptors.map { $0.id.rawValue }), ["SET-029", "SET-030", "SET-031", "SET-035", "SET-081"])

        let expected: [(String, String, Bool, SettingScopeKind, ConfigurationEffect, ConfigurationTransitionRequirement)] = [
            ("SET-029", "isInstallConfirmationEnabled", true, .global, .nextOperation, .none),
            ("SET-030", "isClearCustomizationsOnUninstallEnabled", true, .global, .nextOperation, .none),
            ("SET-031", "isAutoLaunchAppAfterInstallEnabled", false, .global, .nextOperation, .none),
            ("SET-035", "isAppLimitDisabled", false, .device, .drainOwnerWork, .drain),
            ("SET-081", "permissionCheckingDisabled", true, .global, .nextOperation, .none)
        ]
        for (id, alias, defaultValue, scope, effect, transition) in expected {
            let descriptor = try XCTUnwrap(registry.descriptor(for: SettingID(id)))
            XCTAssertEqual(descriptor.aliases, [alias])
            XCTAssertEqual(descriptor.valueKind, .boolean)
            XCTAssertEqual(descriptor.upstreamDefault, .value(SettingValue(boolean: defaultValue)))
            XCTAssertEqual(descriptor.definition.allowedValues, [SettingValue(boolean: false), SettingValue(boolean: true)])
            XCTAssertEqual(descriptor.businessOwner, .operations)
            XCTAssertEqual(descriptor.writer, .configuration)
            XCTAssertEqual(descriptor.scopes, [scope])
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping)
            XCTAssertEqual(descriptor.definition.effect, effect)
            XCTAssertEqual(descriptor.definition.transition, transition)
            XCTAssertTrue(descriptor.definition.requiresExplicitAuthorization)
        }

        let permissionChecks = try XCTUnwrap(registry.descriptor(for: SettingID("SET-081")))
        XCTAssertEqual(permissionChecks.acceptedOverride, .value(SettingValue(boolean: false)))
        XCTAssertEqual(permissionChecks.defaultOrigin, .acceptedByStoreOverride)
        XCTAssertEqual(permissionChecks.effectiveDefault, .value(SettingValue(boolean: false)))
    }

    func testEveryConfigurationLeafAcceptsItsAliasAtTheDeclaredScope() throws {
        let fixture = try M11SettingsFixture()
        for (offset, descriptor) in try M11Settings.configurationDescriptors().enumerated() {
            let scope = try XCTUnwrap(fixture.settingScope(for: descriptor))
            let current = try fixture.snapshot(scope: scope, revision: UInt64(offset + 1))
            let candidate = try fixture.candidate(against: current, entries: [
                SettingCandidateEntry(identifier: try XCTUnwrap(descriptor.aliases.first), value: .boolean(true))
            ])
            let result = try M11Settings.configurationSchema().validate(
                candidate,
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: fixture.generations(for: scope),
                at: fixture.now
            )
            XCTAssertTrue(result.isValid, descriptor.id.rawValue)
            let accepted = try XCTUnwrap(result.proposedSnapshot)
            let value = try XCTUnwrap(accepted.setting(descriptor.id))
            XCTAssertEqual(value.identity.scope, scope)
            XCTAssertEqual(value.businessOwner, .operations)
            XCTAssertEqual(value.value, SettingValue(boolean: true))
            XCTAssertEqual(accepted.revision.rawValue, current.revision.rawValue + 1)
        }
    }

    func testEveryConfigurationLeafRejectsWrongTypesAtomically() throws {
        let fixture = try M11SettingsFixture()
        for (offset, descriptor) in try M11Settings.configurationDescriptors().enumerated() {
            let scope = try XCTUnwrap(fixture.settingScope(for: descriptor))
            let current = try fixture.snapshot(scope: scope, revision: UInt64(offset + 10))
            let candidate = try fixture.candidate(against: current, entries: [
                SettingCandidateEntry(
                    identifier: descriptor.id.rawValue,
                    value: .string("not-a-boolean")
                )
            ])
            let result = try M11Settings.configurationSchema().validate(
                candidate,
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: fixture.generations(for: scope),
                at: fixture.now
            )
            XCTAssertFalse(result.isValid, descriptor.id.rawValue)
            XCTAssertNil(result.proposedSnapshot, descriptor.id.rawValue)
            XCTAssertTrue(result.normalizedChanges.isEmpty, descriptor.id.rawValue)
            XCTAssertTrue(current.settings.isEmpty, descriptor.id.rawValue)
        }
    }

    func testGlobalAndDeviceProjectionsResolveExactDefaultsAtFrozenRevisions() throws {
        let fixture = try M11SettingsFixture()
        let global = try M11GlobalConfiguration(
            snapshot: fixture.snapshot(scope: fixture.globalScope, revision: 7),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 7)
        )
        XCTAssertTrue(global.isInstallConfirmationEnabled)
        XCTAssertTrue(global.isClearCustomizationsOnUninstallEnabled)
        XCTAssertFalse(global.isAutoLaunchAppAfterInstallEnabled)
        XCTAssertFalse(global.permissionCheckingDisabled, "The accepted byStore override enables checks by default.")
        XCTAssertEqual(global.revision.rawValue, 7)

        let device = try M11DeviceConfiguration(
            snapshot: fixture.snapshot(scope: fixture.deviceScope, revision: 11),
            expectedScope: fixture.deviceScope,
            expectedRevision: ConfigurationRevision(rawValue: 11)
        )
        XCTAssertFalse(device.isAppLimitDisabled)
        XCTAssertEqual(device.scope, fixture.deviceScope)
        XCTAssertEqual(device.revision.rawValue, 11)
    }

    func testGlobalAndDeviceProjectionRejectWrongScopeSchemaAndStaleRevision() throws {
        let fixture = try M11SettingsFixture()
        let deviceSnapshot = try fixture.snapshot(scope: fixture.deviceScope, revision: 4)
        XCTAssertThrowsError(try M11GlobalConfiguration(
            snapshot: deviceSnapshot,
            expectedScope: fixture.deviceScope,
            expectedRevision: ConfigurationRevision(rawValue: 4)
        ))

        let globalSnapshot = try fixture.snapshot(scope: fixture.globalScope, revision: 4)
        XCTAssertThrowsError(try M11GlobalConfiguration(
            snapshot: globalSnapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 5)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try M11DeviceConfiguration(
            snapshot: globalSnapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 4)
        ))

        let wrongSchema = try fixture.snapshot(scope: fixture.globalScope, revision: 4, schemaVersion: 2)
        XCTAssertThrowsError(try M11GlobalConfiguration(
            snapshot: wrongSchema,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 4)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testCommittedOwnerProjectionReadsCanonicalSettingsAndRejectsMalformedRows() throws {
        let fixture = try M11SettingsFixture()
        let rows = try [
            fixture.setting("SET-029", SettingValue(boolean: false), scope: fixture.globalScope),
            fixture.setting("SET-030", SettingValue(boolean: false), scope: fixture.globalScope),
            fixture.setting("SET-031", SettingValue(boolean: true), scope: fixture.globalScope),
            fixture.setting("SET-081", SettingValue(boolean: true), scope: fixture.globalScope)
        ]
        let snapshot = try fixture.snapshot(scope: fixture.globalScope, revision: 8, settings: rows)
        let result = try M11GlobalConfiguration(
            snapshot: snapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: snapshot.revision
        )
        XCTAssertFalse(result.isInstallConfirmationEnabled)
        XCTAssertFalse(result.isClearCustomizationsOnUninstallEnabled)
        XCTAssertTrue(result.isAutoLaunchAppAfterInstallEnabled)
        XCTAssertTrue(result.permissionCheckingDisabled)

        let wrongOwner = try fixture.snapshot(
            scope: fixture.globalScope,
            revision: 9,
            settings: [fixture.setting("SET-029", SettingValue(boolean: false), scope: fixture.globalScope, owner: .application)]
        )
        XCTAssertThrowsError(try M11GlobalConfiguration(
            snapshot: wrongOwner,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongOwner.revision
        ))

        let wrongType = try fixture.snapshot(
            scope: fixture.globalScope,
            revision: 10,
            settings: [fixture.setting("SET-029", try SettingValue(string: "false"), scope: fixture.globalScope)]
        )
        XCTAssertThrowsError(try M11GlobalConfiguration(
            snapshot: wrongType,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongType.revision
        ))
    }

    func testLegacyAliasesNormalizeThroughCFGv1AndOwnerReadsRoundTrip() throws {
        let fixture = try M11SettingsFixture()
        let initial = try fixture.snapshot(scope: fixture.globalScope, revision: 3)
        let candidate = try fixture.candidate(
            against: initial,
            entries: [
                SettingCandidateEntry(identifier: "isInstallConfirmationEnabled", value: .boolean(false)),
                SettingCandidateEntry(identifier: "permissionCheckingDisabled", value: .boolean(true))
            ]
        )
        let result = try M11Settings.configurationSchema().validate(
            candidate,
            against: initial,
            expectedRevision: initial.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        XCTAssertTrue(result.isValid)
        let committed = try XCTUnwrap(result.proposedSnapshot)
        XCTAssertEqual(committed.revision.rawValue, 4)
        XCTAssertEqual(Set(committed.settings.map { $0.identity.id.rawValue }), [
            "SET-029", "SET-030", "SET-031", "SET-081"
        ])
        let ownerView = try M11GlobalConfiguration(
            snapshot: committed,
            expectedScope: fixture.globalScope,
            expectedRevision: committed.revision
        )
        XCTAssertFalse(ownerView.isInstallConfirmationEnabled)
        XCTAssertTrue(ownerView.isClearCustomizationsOnUninstallEnabled)
        XCTAssertFalse(ownerView.isAutoLaunchAppAfterInstallEnabled)
        XCTAssertTrue(ownerView.permissionCheckingDisabled)
        XCTAssertTrue(initial.settings.isEmpty, "Candidate normalization must leave the previous snapshot intact.")
        XCTAssertEqual(initial.revision.rawValue, 3)
    }

    func testInvalidCandidateRejectsWholeSnapshotAndDoesNotPartiallyAccept() throws {
        let fixture = try M11SettingsFixture()
        let initial = try fixture.snapshot(scope: fixture.globalScope, revision: 20, settings: [
            fixture.setting("SET-029", SettingValue(boolean: true), scope: fixture.globalScope)
        ])
        let candidate = try fixture.candidate(against: initial, entries: [
            SettingCandidateEntry(identifier: "SET-029", value: .boolean(false)),
            SettingCandidateEntry(identifier: "SET-030", value: .string("false"))
        ])
        let result = try M11Settings.configurationSchema().validate(
            candidate,
            against: initial,
            expectedRevision: initial.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        XCTAssertFalse(result.isValid)
        XCTAssertNil(result.proposedSnapshot)
        XCTAssertTrue(result.normalizedChanges.isEmpty)
        XCTAssertEqual(initial.setting(try SettingID("SET-029"))?.value, SettingValue(boolean: true))
        XCTAssertEqual(initial.revision.rawValue, 20)
    }

    func testUnknownDuplicateAndConflictingAliasesAreRejected() throws {
        let fixture = try M11SettingsFixture()
        let initial = try fixture.snapshot(scope: fixture.globalScope, revision: 1)
        let schema = try M11Settings.configurationSchema()
        let invalidEntries: [[SettingCandidateEntry]] = [
            [try SettingCandidateEntry(identifier: "SET-999", value: .boolean(true))],
            [
                try SettingCandidateEntry(identifier: "SET-029", value: .boolean(false)),
                try SettingCandidateEntry(identifier: "SET-029", value: .boolean(true))
            ],
            [
                try SettingCandidateEntry(identifier: "SET-029", value: .boolean(false)),
                try SettingCandidateEntry(identifier: "isInstallConfirmationEnabled", value: .boolean(false))
            ]
        ]
        for entries in invalidEntries {
            let result = try schema.validate(
                fixture.candidate(against: initial, entries: entries),
                against: initial,
                expectedRevision: initial.revision.rawValue,
                currentGenerations: ContextGenerations(),
                at: fixture.now
            )
            XCTAssertFalse(result.isValid)
            XCTAssertNil(result.proposedSnapshot)
        }
    }

    func testDevicePreferenceCarriesOnlyDeviceScopedDrainEffect() throws {
        let fixture = try M11SettingsFixture()
        let descriptor = try XCTUnwrap(M11Settings.configurationDescriptors().first { $0.id.rawValue == "SET-035" })
        let current = try fixture.snapshot(scope: fixture.deviceScope, revision: 7)
        let change = try SettingCandidateEntry(identifier: "isAppLimitDisabled", value: .boolean(true))
        let result = try M11Settings.configurationSchema().validate(
            fixture.candidate(against: current, entries: [change]),
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 4)),
            at: fixture.now
        )
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(descriptor.scopes, [.device])
        XCTAssertEqual(descriptor.businessOwner, .operations)
        XCTAssertEqual(descriptor.definition.effect, .drainOwnerWork)
        XCTAssertEqual(descriptor.definition.transition, .drain)
        XCTAssertFalse(descriptor.definition.transition == .restart)

        let draft = try ConfigDraft(
            scope: fixture.deviceScope,
            baseSnapshotID: current.id,
            context: fixture.context(for: current),
            changes: [SettingChange.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: descriptor.id, scope: fixture.deviceScope)
            )]
        )
        let plan = try draft.validate(
            against: current,
            definitions: [descriptor.id: descriptor.definition],
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 4)),
            at: fixture.now
        )
        XCTAssertEqual(plan.affectedOwners, [.operations])
        XCTAssertEqual(plan.effects, [.drainOwnerWork])
        XCTAssertEqual(plan.transitions, [.drain])
        XCTAssertFalse(plan.transitions.contains(.restart))
    }

    func testOwnerStateSchemaKeepsM11AndDerivedLeavesOutOfCFGv1() throws {
        let ownerDescriptors = try M11Settings.ownerStateSchema()
        XCTAssertEqual(Set(ownerDescriptors.map { $0.id.rawValue }), ["SET-073", "SET-075", "SET-076", "SET-080", "SET-092"])
        XCTAssertEqual(Set(try M11Settings.configurationDescriptors().map { $0.id.rawValue }),
                       ["SET-029", "SET-030", "SET-031", "SET-035", "SET-081"])
        XCTAssertEqual(try XCTUnwrap(ownerDescriptors.first { $0.id.rawValue == "SET-092" }).scope, .teamAndDevice)
        XCTAssertTrue(ownerDescriptors.filter(\.isDerivedReadOnly).allSatisfy { $0.migration == .ownerReconstruction && $0.effect == .none })
        XCTAssertEqual(try XCTUnwrap(ownerDescriptors.first { $0.id.rawValue == "SET-073" }).defaultValue, .absent)
        XCTAssertEqual(try XCTUnwrap(ownerDescriptors.first { $0.id.rawValue == "SET-075" }).defaultValue,
                       .value(SettingValue(boolean: false)))
    }

    func testOwnerStateMigrationValidatesListsReconstructsOSFactsAndBindsAppLimit() throws {
        let fixture = try M11SettingsFixture()
        let deviceIdentity = try Scope(
            installationID: fixture.installationID,
            deviceID: fixture.deviceID
        )
        let accountID = AccountID(rawValue: M11SettingsFixture.uuid(3))
        let teamID = AppleTeamID("TEAM123456")
        let teamDevice = try Scope(
            installationID: fixture.installationID,
            accountID: accountID,
            teamID: teamID,
            deviceID: fixture.deviceID
        )
        let entries = try [
            M11LegacySettingEntry(key: "legacySideloadedApps", value: SettingValue(stringList: ["com.example.one", "org.sample.two"])),
            M11LegacySettingEntry(key: "patchedApps", value: SettingValue(stringList: ["com.example.one"])),
            M11LegacySettingEntry(key: "activeAppLimitIncludesExtensions", value: SettingValue(boolean: true)),
            M11LegacySettingEntry(key: "isCowExploitSupported", value: SettingValue(boolean: false)),
            M11LegacySettingEntry(key: "activeAppsLimit", value: SettingValue(integer: 10)),
            M11LegacySettingEntry(key: "futureOwnerKey", value: SettingValue(string: "private-value"))
        ]
        let migration = try M11Settings.migrateOwnerState(
            entries,
            sourceSchema: .unversionedUserDefaults,
            deviceScope: deviceIdentity,
            teamDeviceScope: teamDevice,
            operatingSystemVersion: M11OperatingSystemVersion(major: 16, minor: 1, patch: 2)
        )
        XCTAssertEqual(migration.schemaVersion, M11OwnerStateMigration.currentSchemaVersion)
        XCTAssertEqual(migration.deviceState.scope, deviceIdentity)
        XCTAssertEqual(migration.deviceState.legacySideloadedApps?.map(\.rawValue), ["com.example.one", "org.sample.two"])
        XCTAssertEqual(migration.deviceState.patchedApps?.map(\.rawValue), ["com.example.one"])
        XCTAssertFalse(migration.deviceState.activeAppLimitIncludesExtensions)
        XCTAssertTrue(migration.deviceState.isCowExploitSupported, "OS facts are recomputed; the persisted false is not trusted.")
        XCTAssertEqual(migration.teamDeviceActiveAppsLimit?.scope, teamDevice)
        XCTAssertEqual(migration.teamDeviceActiveAppsLimit?.value, 10)
        XCTAssertEqual(migration.unconsumedLegacyKeys, ["futureOwnerKey"])
        XCTAssertEqual(migration.unconsumedLegacyEntries, [
            try M11LegacySettingEntry(key: "futureOwnerKey", value: SettingValue(string: "private-value"))
        ])
        XCTAssertEqual(migration.reconstructedDerivedSettingIDs.map(\.rawValue), ["SET-075", "SET-080"])
        XCTAssertFalse(String(describing: migration).contains("private-value"))
        XCTAssertFalse(String(reflecting: migration).contains("private-value"))
        XCTAssertEqual(
            try M11Settings.migrateOwnerState(
                entries,
                sourceSchema: .version(1),
                deviceScope: deviceIdentity,
                teamDeviceScope: teamDevice,
                operatingSystemVersion: M11OperatingSystemVersion(major: 16, minor: 1, patch: 2)
            ),
            migration,
            "The versioned migration is deterministic and restart-safe."
        )
    }

    func testOwnerMigrationRejectsCorruptDuplicatesAndUnsupportedVersions() throws {
        let fixture = try M11SettingsFixture()
        let scope = try Scope(installationID: fixture.installationID, deviceID: fixture.deviceID)
        let version = try M11OperatingSystemVersion(major: 16, minor: 2)
        let invalidSets: [[M11LegacySettingEntry]] = [
            [try M11LegacySettingEntry(key: "legacySideloadedApps", value: SettingValue(boolean: true))],
            [try M11LegacySettingEntry(key: "legacySideloadedApps", value: SettingValue(stringList: ["not-a-bundle-id"]))],
            [
                try M11LegacySettingEntry(key: "SET-073", value: SettingValue(stringList: ["com.example.app"])),
                try M11LegacySettingEntry(key: "legacySideloadedApps", value: SettingValue(stringList: ["com.example.app"]))
            ],
            [try M11LegacySettingEntry(key: "activeAppsLimit", value: SettingValue(integer: 0))],
            [try M11LegacySettingEntry(key: "isCowExploitSupported", value: SettingValue(string: "true"))]
        ]
        for entries in invalidSets {
            XCTAssertThrowsError(try M11Settings.migrateOwnerState(
                entries,
                sourceSchema: .unversionedUserDefaults,
                deviceScope: scope,
                operatingSystemVersion: version
            ))
        }
        XCTAssertThrowsError(try M11Settings.migrateOwnerState(
            [],
            sourceSchema: .version(2),
            deviceScope: scope,
            operatingSystemVersion: version
        ))
        XCTAssertThrowsError(try M11Settings.migrateOwnerState(
            [],
            sourceSchema: .version(1),
            deviceScope: fixture.globalScope.identity,
            operatingSystemVersion: version
        ))
    }

    func testOwnerMigrationDoesNotApplyTeamDeviceLimitWithoutExactScope() throws {
        let fixture = try M11SettingsFixture()
        let scope = try Scope(installationID: fixture.installationID, deviceID: fixture.deviceID)
        let migration = try M11Settings.migrateOwnerState(
            [try M11LegacySettingEntry(key: "activeAppsLimit", value: SettingValue(integer: 10))],
            sourceSchema: .unversionedUserDefaults,
            deviceScope: scope,
            operatingSystemVersion: M11OperatingSystemVersion(major: 15),
        )
        XCTAssertNil(migration.teamDeviceActiveAppsLimit)
        XCTAssertEqual(migration.unconsumedLegacyKeys, ["activeAppsLimit"])
        XCTAssertEqual(migration.unconsumedLegacyEntries.first?.value.integerValue, 10)

        let wrongDevice = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: M11SettingsFixture.uuid(8)),
            teamID: AppleTeamID("TEAM123456"),
            deviceID: DeviceID(rawValue: M11SettingsFixture.uuid(9))
        )
        XCTAssertThrowsError(try M11Settings.migrateOwnerState(
            [try M11LegacySettingEntry(key: "activeAppsLimit", value: SettingValue(integer: 10))],
            sourceSchema: .unversionedUserDefaults,
            deviceScope: scope,
            teamDeviceScope: wrongDevice,
            operatingSystemVersion: M11OperatingSystemVersion(major: 15)
        ))
    }

    func testOperatingSystemDerivedCompatibilityBoundaries() throws {
        XCTAssertTrue(try M11OperatingSystemVersion(major: 13, minor: 4).activeAppLimitIncludesExtensions)
        XCTAssertFalse(try M11OperatingSystemVersion(major: 15).activeAppLimitIncludesExtensions)
        XCTAssertTrue(try M11OperatingSystemVersion(major: 15, minor: 7, patch: 1).cowExploitCompatibilityWindow)
        XCTAssertFalse(try M11OperatingSystemVersion(major: 15, minor: 7, patch: 2).cowExploitCompatibilityWindow)
        XCTAssertTrue(try M11OperatingSystemVersion(major: 16, minor: 1, patch: 2).cowExploitCompatibilityWindow)
        XCTAssertFalse(try M11OperatingSystemVersion(major: 16, minor: 2).cowExploitCompatibilityWindow)
        XCTAssertThrowsError(try M11OperatingSystemVersion(major: 0))
        XCTAssertThrowsError(try M11OperatingSystemVersion(major: 1, minor: -1))
    }

    func testDescriptionsRedactValuesAndTypesAreSendable() throws {
        requireSendable(M11OperatingSystemVersion.self)
        requireSendable(M11BundleIdentifier.self)
        requireSendable(M11GlobalConfiguration.self)
        requireSendable(M11DeviceConfiguration.self)
        requireSendable(M11DeviceOwnerState.self)
        requireSendable(M11TeamDeviceActiveAppsLimit.self)
        requireSendable(M11LegacySettingEntry.self)
        requireSendable(M11OwnerStateMigration.self)

        let bundle = try M11BundleIdentifier("com.private.example")
        let entry = try M11LegacySettingEntry(key: "private-key", value: SettingValue(string: "private-value"))
        let migration = try M11Settings.migrateOwnerState(
            [entry],
            sourceSchema: .unversionedUserDefaults,
            deviceScope: Scope(installationID: M11SettingsFixture.installationID, deviceID: M11SettingsFixture.deviceID),
            operatingSystemVersion: M11OperatingSystemVersion(major: 15)
        )
        for value in [String(describing: bundle), String(reflecting: bundle), String(describing: entry),
                      String(reflecting: entry), String(describing: migration), String(reflecting: migration)] {
            XCTAssertFalse(value.contains("com.private.example"))
            XCTAssertFalse(value.contains("private-value"))
        }
    }

    func testRedactionFixtureBindsSchemaGenerationAndDeterministicReplayIdentity() throws {
        let fixture = try M11SettingsFixture()
        let snapshot = try fixture.snapshot(scope: fixture.deviceScope, revision: 91)
        let candidate = try fixture.candidate(against: snapshot, entries: [
            SettingCandidateEntry(identifier: "SET-035", value: .boolean(true))
        ])

        let frozenContext = try XCTUnwrap(candidate.context)
        XCTAssertEqual(snapshot.schemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(candidate.baseSnapshotID, snapshot.id)
        XCTAssertEqual(frozenContext.scope, snapshot.scope.identity)
        XCTAssertEqual(frozenContext.configurationRevision, snapshot.revision)
        XCTAssertEqual(frozenContext.generations.device, DeviceGeneration(rawValue: 4))
        XCTAssertEqual(frozenContext.operationID, OperationID(rawValue: M11SettingsFixture.uuid(5)))

        let legacyEntries = [
            try M11LegacySettingEntry(key: "private-key", value: SettingValue(string: "private-value"))
        ]
        let deviceScope = try Scope(installationID: fixture.installationID, deviceID: fixture.deviceID)
        let firstMigration = try M11Settings.migrateOwnerState(
            legacyEntries,
            sourceSchema: .version(M11OwnerStateMigration.currentSchemaVersion),
            deviceScope: deviceScope,
            operatingSystemVersion: M11OperatingSystemVersion(major: 15)
        )
        let replayedMigration = try M11Settings.migrateOwnerState(
            legacyEntries,
            sourceSchema: .version(M11OwnerStateMigration.currentSchemaVersion),
            deviceScope: deviceScope,
            operatingSystemVersion: M11OperatingSystemVersion(major: 15)
        )
        XCTAssertEqual(replayedMigration, firstMigration)
        for value in [String(describing: candidate), String(reflecting: candidate),
                      String(describing: firstMigration), String(reflecting: firstMigration)] {
            XCTAssertFalse(value.contains("private-value"))
        }
    }
}

private struct M11SettingsFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let installationID = Self.installationID
    let deviceID = Self.deviceID
    let globalScope: SettingScope
    let deviceScope: SettingScope

    init() throws {
        globalScope = try SettingScope(installationID: Self.installationID)
        deviceScope = try SettingScope(installationID: Self.installationID, deviceID: Self.deviceID)
    }

    func snapshot(
        scope: SettingScope,
        revision: UInt64,
        schemaVersion: UInt32 = SettingSchema.v1Version,
        settings: [ConfigurationSetting] = []
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: schemaVersion,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: scope,
            settings: settings
        )
    }

    func setting(
        _ id: String,
        _ value: SettingValue,
        scope: SettingScope,
        owner: ConfigurationModule = .operations
    ) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(id), scope: scope),
            value: value,
            businessOwner: owner
        )
    }

    func settingScope(for descriptor: SettingDescriptor) -> SettingScope? {
        guard descriptor.scopes.count == 1, let kind = descriptor.scopes.first else { return nil }
        switch kind {
        case .global: return globalScope
        case .device: return deviceScope
        default: return nil
        }
    }

    func generations(for scope: SettingScope) -> ContextGenerations {
        scope.kind == .device ? ContextGenerations(device: DeviceGeneration(rawValue: 4)) : ContextGenerations()
    }

    func candidate(against snapshot: ConfigSnapshot, entries: [SettingCandidateEntry]) throws -> ConfigurationCandidate {
        let generations = snapshot.scope.kind == .device
            ? ContextGenerations(device: DeviceGeneration(rawValue: 4))
            : ContextGenerations()
        return try ConfigurationCandidate(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: FrozenContext(
                operationID: OperationID(rawValue: Self.uuid(5)),
                scope: snapshot.scope.identity,
                configurationRevision: snapshot.revision,
                generations: generations,
                deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
                interactionPolicy: .foreground
            ),
            entries: entries
        )
    }

    func context(for snapshot: ConfigSnapshot) throws -> FrozenContext {
        let generations = snapshot.scope.kind == .device
            ? ContextGenerations(device: DeviceGeneration(rawValue: 4))
            : ContextGenerations()
        return try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(6)),
            scope: snapshot.scope.identity,
            configurationRevision: snapshot.revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
    }

    static let installationID = InstallationID(rawValue: uuid(1))
    static let deviceID = DeviceID(rawValue: uuid(2))

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
