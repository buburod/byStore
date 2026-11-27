import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0015Tests: XCTestCase {
    func testFourteenSettingContractsKeepConfigurationAndOwnerStorageSeparate() throws {
        let descriptors = try M08Settings.configurationDescriptors()
        XCTAssertEqual(descriptors.count, 12)
        let registry = try M08Settings.configurationRegistry()
        let expected: [(String, String, Bool)] = [
            ("SET-039", "customizeInfoPlist", false),
            ("SET-044", "customizeAppIcon", false),
            ("SET-051", "preferResignedIPA", true),
            ("SET-052", "isExportResignedAppEnabled", false),
            ("SET-082", "isBundleIDVerificationEnabled", true),
            ("SET-083", "isiOSVersionVerificationEnabled", true),
            ("SET-084", "isAppVersionVerificationEnabled", true),
            ("SET-085", "isChecksumVerificationEnabled", true),
            ("SET-086", "isFileSizeVerificationEnabled", false),
            ("SET-087", "appVerificationDisabled", false)
        ]
        for (id, alias, defaultValue) in expected {
            let descriptor = try XCTUnwrap(registry.descriptor(for: SettingID(id)))
            XCTAssertEqual(descriptor.aliases, [alias], id)
            XCTAssertEqual(descriptor.valueKind, .boolean, id)
            XCTAssertEqual(descriptor.upstreamDefault, .value(SettingValue(boolean: defaultValue)), id)
            XCTAssertEqual(descriptor.acceptedOverride, .absent, id)
            XCTAssertEqual(descriptor.businessOwner, .artifacts, id)
            XCTAssertEqual(descriptor.writer, .configuration, id)
            XCTAssertEqual(descriptor.scopes, [.global], id)
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping, id)
            XCTAssertEqual(descriptor.definition.effect, .nextOperation, id)
            XCTAssertEqual(descriptor.definition.transition, .none, id)
        }
        XCTAssertFalse(try XCTUnwrap(registry.descriptor(for: SettingID("SET-086"))).materializeDefaultInSnapshot)
        XCTAssertTrue(try XCTUnwrap(registry.descriptor(for: SettingID("SET-085"))).materializeDefaultInSnapshot)

        let extensions = try XCTUnwrap(registry.descriptor(for: SettingID("SET-048")))
        XCTAssertEqual(extensions.aliases, ["customizeAppExtensions"])
        XCTAssertEqual(extensions.upstreamDefault, .value(try SettingValue(string: "prompt-user")))
        XCTAssertEqual(extensions.definition.allowedValues?.compactMap(\.stringValue).sorted(), [
            "keep-all", "prompt-user", "remove-all", "use-main-profile"
        ])
        XCTAssertEqual(extensions.valueKind, .string)
        XCTAssertEqual(extensions.acceptedOverride, .absent)
        XCTAssertEqual(extensions.businessOwner, .artifacts)
        XCTAssertEqual(extensions.writer, .configuration)
        XCTAssertEqual(extensions.scopes, [.global])
        XCTAssertEqual(extensions.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(extensions.definition.effect, .nextOperation)
        XCTAssertEqual(extensions.definition.transition, .none)
        let importMode = try XCTUnwrap(registry.descriptor(for: SettingID("SET-049")))
        XCTAssertEqual(importMode.aliases, ["appImportSourceMode"])
        XCTAssertEqual(importMode.upstreamDefault, .value(try SettingValue(string: "prompt")))
        XCTAssertEqual(importMode.definition.allowedValues?.compactMap(\.stringValue).sorted(), ["files", "prompt", "url"])
        XCTAssertEqual(importMode.valueKind, .string)
        XCTAssertEqual(importMode.acceptedOverride, .absent)
        XCTAssertEqual(importMode.businessOwner, .artifacts)
        XCTAssertEqual(importMode.writer, .configuration)
        XCTAssertEqual(importMode.scopes, [.global])
        XCTAssertEqual(importMode.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(importMode.definition.effect, .nextOperation)
        XCTAssertEqual(importMode.definition.transition, .none)

        XCTAssertNil(registry.descriptor(for: try SettingID("SET-127")))
        XCTAssertNil(registry.descriptor(for: try SettingID("SET-130")))
        let ownerDescriptors = try M08Settings.applicationSettingDescriptors()
        XCTAssertEqual(ownerDescriptors.map { $0.id.rawValue }, ["SET-127", "SET-130"])
        XCTAssertTrue(ownerDescriptors.allSatisfy {
            $0.businessOwner == .artifacts && $0.writer == .artifacts && $0.scope == .application
                && $0.storage == .ownerDatabaseAndProtectedBytes && $0.privacy == .privateMetadata
                && $0.migration == .explicitAliasMapping && $0.effect == .nextOperation
                && $0.transition == .none && $0.isSensitive
        })
        XCTAssertEqual(ownerDescriptors.first?.kind, .propertyListDictionary)
        XCTAssertEqual(ownerDescriptors.first?.defaultValue, .absent)
        XCTAssertEqual(ownerDescriptors.last?.kind, .protectedPNGAndBoolean)
        XCTAssertEqual(ownerDescriptors.last?.defaultValue, .absentAndDisabled)
        XCTAssertEqual(ownerDescriptors.last?.aliases.sorted(), ["alternateIconURL", "hasAlternateIcon"])
    }

    func testDescriptorRegistryAcceptsOnlyExactGlobalTypesAndOwners() throws {
        let fixture = try M08Fixture()
        for descriptor in try M08Settings.configurationDescriptors() {
            let value = try fixture.validValue(for: descriptor.id.rawValue)
            let allowed = SettingChange(
                identity: SettingIdentity(id: descriptor.id, scope: fixture.globalScope),
                action: .set(value)
            )
            XCTAssertNil(descriptor.definition.accepts(allowed), descriptor.id.rawValue)

            let wrongScope = SettingChange(
                identity: SettingIdentity(id: descriptor.id, scope: fixture.deviceScope),
                action: .set(value)
            )
            XCTAssertEqual(descriptor.definition.accepts(wrongScope), .wrongScope, descriptor.id.rawValue)

            let wrongType = SettingChange(
                identity: SettingIdentity(id: descriptor.id, scope: fixture.globalScope),
                action: .set(SettingValue(integer: 12))
            )
            XCTAssertEqual(descriptor.definition.accepts(wrongType), .wrongValueType, descriptor.id.rawValue)
        }
        let extensionPolicy = try XCTUnwrap((try M08Settings.configurationRegistry()).descriptor(for: SettingID("SET-048")))
        XCTAssertEqual(extensionPolicy.definition.accepts(SettingChange(
            identity: SettingIdentity(id: extensionPolicy.id, scope: fixture.globalScope),
            action: .set(try SettingValue(string: "remove-unknown"))
        )), .valueNotAllowed)
        let importMode = try XCTUnwrap((try M08Settings.configurationRegistry()).descriptor(for: SettingID("SET-049")))
        XCTAssertEqual(importMode.definition.accepts(SettingChange(
            identity: SettingIdentity(id: importMode.id, scope: fixture.globalScope),
            action: .set(try SettingValue(string: "path"))
        )), .valueNotAllowed)
    }

    func testGlobalProjectionResolvesDefaultsAndFreezesEverySettingAtOneRevision() throws {
        let fixture = try M08Fixture()
        let defaultProjection = try M08GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 5), expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 5)
        )
        XCTAssertEqual(defaultProjection.scope, fixture.globalScope)
        XCTAssertEqual(defaultProjection.snapshotID.revision.rawValue, 5)
        XCTAssertEqual(defaultProjection.schemaVersion, SettingSchema.v1Version)
        XCTAssertFalse(defaultProjection.customizeInfoPlist)
        XCTAssertFalse(defaultProjection.customizeAppIcon)
        XCTAssertEqual(defaultProjection.customizeAppExtensions, .promptUser)
        XCTAssertEqual(defaultProjection.appImportSourceMode, .prompt)
        XCTAssertTrue(defaultProjection.preferResignedIPA)
        XCTAssertFalse(defaultProjection.isExportResignedAppEnabled)
        XCTAssertTrue(defaultProjection.isBundleIDVerificationEnabled)
        XCTAssertTrue(defaultProjection.isiOSVersionVerificationEnabled)
        XCTAssertTrue(defaultProjection.isAppVersionVerificationEnabled)
        XCTAssertTrue(defaultProjection.isChecksumVerificationEnabled)
        XCTAssertFalse(defaultProjection.isFileSizeVerificationEnabled)
        XCTAssertFalse(defaultProjection.appVerificationDisabled)

        let explicitRows = try M08Settings.configurationDescriptors().map { descriptor in
            ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: fixture.globalScope),
                value: try fixture.validValue(for: descriptor.id.rawValue),
                businessOwner: .artifacts
            )
        }
        let explicitSnapshot = try fixture.snapshot(revision: 6, settings: explicitRows)
        let explicit = try M08GlobalConfiguration(
            snapshot: explicitSnapshot, expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 6)
        )
        XCTAssertTrue(explicit.customizeInfoPlist)
        XCTAssertTrue(explicit.customizeAppIcon)
        XCTAssertEqual(explicit.customizeAppExtensions, .removeAll)
        XCTAssertEqual(explicit.appImportSourceMode, .url)
        XCTAssertFalse(explicit.preferResignedIPA)
        XCTAssertTrue(explicit.isExportResignedAppEnabled)
        XCTAssertFalse(explicit.isBundleIDVerificationEnabled)
        XCTAssertFalse(explicit.isiOSVersionVerificationEnabled)
        XCTAssertFalse(explicit.isAppVersionVerificationEnabled)
        XCTAssertFalse(explicit.isChecksumVerificationEnabled)
        XCTAssertTrue(explicit.isFileSizeVerificationEnabled)
        XCTAssertTrue(explicit.appVerificationDisabled)
        XCTAssertFalse(explicit.shouldVerifyFileSize(expectedSizeAvailable: false))

        let frozen = M08FrozenJobConfiguration(configuration: explicit)
        XCTAssertEqual(frozen.revision, ConfigurationRevision(rawValue: 6))
        XCTAssertEqual(frozen.snapshotID, explicit.snapshotID)
        XCTAssertTrue(frozen.configuration.customizeInfoPlist)
        XCTAssertEqual(explicit.description, "M08GlobalConfiguration(<redacted>)")
        XCTAssertEqual(frozen.debugDescription, "M08FrozenJobConfiguration(<redacted>)")
    }

    func testFrozenProjectionSurvivesLaterPreferenceRevisionAndKeepsMandatorySafety() async throws {
        let fixture = try M08Fixture()
        let initial = try fixture.snapshot(revision: 40, settings: [
            fixture.setting("SET-082", SettingValue(boolean: true)),
            fixture.setting("SET-083", SettingValue(boolean: true)),
            fixture.setting("SET-084", SettingValue(boolean: true)),
            fixture.setting("SET-085", SettingValue(boolean: true)),
            fixture.setting("SET-087", SettingValue(boolean: false))
        ])
        let port = M08ConfigurationPortStub(snapshot: initial)
        let firstProjection = try await M08Settings.loadGlobalConfiguration(
            from: port,
            expectedScope: fixture.globalScope,
            expectedRevision: initial.revision
        )
        let frozen = M08FrozenJobConfiguration(configuration: firstProjection)

        let changed = try fixture.snapshot(revision: 41, settings: [
            fixture.setting("SET-082", SettingValue(boolean: false)),
            fixture.setting("SET-083", SettingValue(boolean: false)),
            fixture.setting("SET-084", SettingValue(boolean: false)),
            fixture.setting("SET-085", SettingValue(boolean: false)),
            fixture.setting("SET-086", SettingValue(boolean: false)),
            fixture.setting("SET-087", SettingValue(boolean: true))
        ])
        await port.replaceSnapshot(changed)
        let secondProjection = try await M08Settings.loadGlobalConfiguration(
            from: port,
            expectedScope: fixture.globalScope,
            expectedRevision: changed.revision
        )
        let secondFrozen = M08FrozenJobConfiguration(configuration: secondProjection)

        XCTAssertEqual(frozen.revision, ConfigurationRevision(rawValue: 40))
        XCTAssertTrue(frozen.configuration.isBundleIDVerificationEnabled)
        XCTAssertFalse(frozen.configuration.appVerificationDisabled)
        XCTAssertTrue(frozen.configuration.shouldVerifyFileSize(expectedSizeAvailable: true))
        XCTAssertTrue(frozen.configuration.verificationPolicy.mandatoryStructuralSafetyEnabled)

        XCTAssertEqual(secondFrozen.revision, ConfigurationRevision(rawValue: 41))
        XCTAssertFalse(secondFrozen.configuration.isBundleIDVerificationEnabled)
        XCTAssertTrue(secondFrozen.configuration.appVerificationDisabled)
        XCTAssertFalse(secondFrozen.configuration.shouldVerifyFileSize(expectedSizeAvailable: true))
        XCTAssertTrue(secondFrozen.configuration.verificationPolicy.mandatoryStructuralSafetyEnabled)
        XCTAssertEqual(frozen.configuration.revision, ConfigurationRevision(rawValue: 40))
        XCTAssertNotEqual(frozen.snapshotID, secondFrozen.snapshotID)
    }

    func testProjectionRejectsStaleHeadersWrongOwnerAndWrongValueTypeWithoutPartialResult() throws {
        let fixture = try M08Fixture()
        let valid = try fixture.setting("SET-039", SettingValue(boolean: true))
        let wrongOwner = ConfigurationSetting(identity: valid.identity, value: valid.value, businessOwner: .configuration)
        assertFailure(.invalidInput) {
            _ = try M08GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7, settings: [wrongOwner]),
                expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 7)
            )
        }
        let wrongType = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-039"), scope: fixture.globalScope),
            value: try SettingValue(string: "true"), businessOwner: .artifacts
        )
        assertFailure(.invalidInput) {
            _ = try M08GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7, settings: [wrongType]),
                expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 7)
            )
        }
        assertFailure(.staleGeneration) {
            _ = try M08GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7), expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 8)
            )
        }
        assertFailure(.staleGeneration) {
            _ = try M08GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7, schemaVersion: 2), expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 7)
            )
        }
        assertFailure(.invalidInput) {
            _ = try M08GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7), expectedScope: fixture.deviceScope,
                expectedRevision: ConfigurationRevision(rawValue: 7)
            )
        }
        XCTAssertEqual(valid.value, SettingValue(boolean: true), "Rejected projection leaves the source row immutable.")
    }

    func testLegacyMigrationRecognizesExactAliasesAndIsPermutationDeterministic() throws {
        let fixture = try M08Fixture()
        let entries = try [
            M08LegacySettingEntry(key: "customizeInfoPlist", value: SettingValue(boolean: true)),
            M08LegacySettingEntry(key: "customizeAppIcon", value: SettingValue(boolean: true)),
            M08LegacySettingEntry(key: "customizeAppExtensions", value: SettingValue(string: "remove-all")),
            M08LegacySettingEntry(key: "appImportSourceMode", value: SettingValue(string: "files")),
            M08LegacySettingEntry(key: "preferResignedIPA", value: SettingValue(boolean: false)),
            M08LegacySettingEntry(key: "isExportResignedAppEnabled", value: SettingValue(boolean: true)),
            M08LegacySettingEntry(key: "isBundleIDVerificationEnabled", value: SettingValue(boolean: false)),
            M08LegacySettingEntry(key: "isiOSVersionVerificationEnabled", value: SettingValue(boolean: false)),
            M08LegacySettingEntry(key: "isAppVersionVerificationEnabled", value: SettingValue(boolean: false)),
            M08LegacySettingEntry(key: "isChecksumVerificationEnabled", value: SettingValue(boolean: false)),
            M08LegacySettingEntry(key: "isFileSizeVerificationEnabled", value: SettingValue(boolean: true)),
            M08LegacySettingEntry(key: "appVerificationDisabled", value: SettingValue(boolean: true)),
            M08LegacySettingEntry(key: "private-unknown-key", value: SettingValue(string: "opaque"))
        ]
        let original = try M08Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: entries
        )
        let reversed = try M08Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: Array(entries.reversed())
        )
        let shuffledIndices = [6, 1, 12, 3, 9, 0, 11, 4, 8, 2, 10, 7, 5]
        let shuffled = try M08Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope,
            entries: shuffledIndices.map { entries[$0] }
        )
        XCTAssertEqual(original, reversed)
        XCTAssertEqual(original, shuffled)
        XCTAssertEqual(original.settings.map { $0.identity.id.rawValue }, original.settings.map { $0.identity.id.rawValue }.sorted())
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.key), ["private-unknown-key"])
        XCTAssertEqual(original.settings.first { $0.identity.id.rawValue == "SET-048" }?.value, try SettingValue(string: "remove-all"))
        XCTAssertEqual(original.settings.first { $0.identity.id.rawValue == "SET-049" }?.value, try SettingValue(string: "files"))
        XCTAssertEqual(original.settings.first { $0.identity.id.rawValue == "SET-087" }?.value, SettingValue(boolean: true))
    }

    func testLegacyEnumFallbackIsNarrowAndWrongTypesDuplicatesAndStaleScopeReject() throws {
        let fixture = try M08Fixture()
        let fallback = try M08Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: [
                M08LegacySettingEntry(key: "customizeAppExtensions", value: SettingValue(string: "old-unknown")),
                M08LegacySettingEntry(key: "appImportSourceMode", value: SettingValue(string: "old-mode"))
            ]
        )
        XCTAssertEqual(fallback.settings.map(\.value), [try SettingValue(string: "prompt-user"), try SettingValue(string: "prompt")])

        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateConfiguration(
                sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope,
                entries: [M08LegacySettingEntry(key: "customizeInfoPlist", value: SettingValue(integer: 1))]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateConfiguration(
                sourceSchema: .version(2), targetScope: fixture.globalScope, entries: []
            )
        }
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateConfiguration(
                sourceSchema: .unversionedUserDefaults, targetScope: fixture.deviceScope, entries: []
            )
        }
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateConfiguration(
                sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope,
                entries: [
                    M08LegacySettingEntry(key: "customizeInfoPlist", value: SettingValue(boolean: false)),
                    M08LegacySettingEntry(key: "CUSTOMIZEINFOPLIST", value: SettingValue(boolean: true))
                ]
            )
        }
        assertFailure(.staleGeneration) {
            _ = try M08Settings.migrateConfiguration(
                sourceSchema: .version(1), targetScope: fixture.globalScope,
                entries: [M08LegacySettingEntry(
                    key: "customizeInfoPlist", value: SettingValue(boolean: true), sourceScopeProvenance: fixture.otherGlobalScope
                )]
            )
        }
    }

    func testLegacyCompatibilityPayloadAcceptsExactBudgetAndRejectsOneByteOver() throws {
        let fixture = try M08Fixture()
        let exactEntries: [M08LegacySettingEntry] = try (0..<16).map { index in
            try M08LegacySettingEntry(
                key: "u\(String(format: "%03d", index))",
                value: try SettingValue(string: String(repeating: "x", count: 4_092))
            )
        }
        let exact = try M08Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: exactEntries
        )
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, 16)

        var oversized = exactEntries
        oversized[0] = try M08LegacySettingEntry(key: oversized[0].key, value: SettingValue(string: String(repeating: "x", count: 4_093)))
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateConfiguration(
                sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: oversized
            )
        }
    }

    func testGlobalMigrationCountsInstallationProvenanceWithinCompatibilityBudget() throws {
        let fixture = try M08Fixture()
        let provenanceBytes = fixture.installationID.rawValue.uuidString.utf8.count
        let entryBytes = ConfigSnapshot.maximumCompatibilityBytes / 16
        let valueBytes = entryBytes - 4 - provenanceBytes
        let exactEntries = try (0..<16).map { index in
            try M08LegacySettingEntry(
                key: "u\(String(format: "%03d", index))",
                value: SettingValue(string: String(repeating: "x", count: valueBytes)),
                sourceScopeProvenance: fixture.globalScope
            )
        }
        let exact = try M08Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: exactEntries
        )
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, 16)

        var oversized = exactEntries
        oversized[0] = try M08LegacySettingEntry(
            key: oversized[0].key,
            value: SettingValue(string: String(repeating: "x", count: valueBytes + 1)),
            sourceScopeProvenance: fixture.globalScope
        )
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateConfiguration(
                sourceSchema: .version(1), targetScope: fixture.globalScope, entries: oversized
            )
        }
    }

    func testSET086MigrationPreservesAbsenceAndStrictBooleanIntent() throws {
        let fixture = try M08Fixture()
        let sourceSchemas: [M08ConfigurationSourceSchema] = [
            .unversionedUserDefaults,
            .version(1)
        ]
        for sourceSchema in sourceSchemas {
            let absent = try M08Settings.migrateConfiguration(
                sourceSchema: sourceSchema,
                targetScope: fixture.globalScope,
                entries: []
            )
            XCTAssertNil(absent.settings.first { $0.identity.id.rawValue == "SET-086" }, "\(sourceSchema)")

            for explicitValue in [false, true] {
                let entry = try M08LegacySettingEntry(
                    key: M08Settings.fileSizeVerificationLegacyAlias,
                    value: SettingValue(boolean: explicitValue),
                    sourceScopeProvenance: fixture.globalScope
                )
                let migrated = try M08Settings.migrateConfiguration(
                    sourceSchema: sourceSchema,
                    targetScope: fixture.globalScope,
                    entries: [entry]
                )
                XCTAssertEqual(
                    migrated.settings.first { $0.identity.id.rawValue == "SET-086" }?.value,
                    SettingValue(boolean: explicitValue),
                    "\(sourceSchema), explicit \(explicitValue)"
                )
            }

            let malformed = try M08LegacySettingEntry(
                key: M08Settings.fileSizeVerificationLegacyAlias,
                value: try SettingValue(string: "false"),
                sourceScopeProvenance: fixture.globalScope
            )
            assertFailure(.invalidInput) {
                _ = try M08Settings.migrateConfiguration(
                    sourceSchema: sourceSchema,
                    targetScope: fixture.globalScope,
                    entries: [malformed]
                )
            }
        }
    }

    func testFileSizeDefaultAndMandatoryVerificationSafetyAreIndependent() throws {
        let fixture = try M08Fixture()
        let absent = try M08GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 1), expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 1)
        )
        XCTAssertFalse(absent.isFileSizeVerificationEnabled)
        XCTAssertFalse(absent.verificationPolicy.verifyFileSizePreference)
        XCTAssertTrue(absent.shouldVerifyFileSize(expectedSizeAvailable: true))
        XCTAssertFalse(absent.shouldVerifyFileSize(expectedSizeAvailable: false))

        let explicitFalse = try M08GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 2, settings: [fixture.setting("SET-086", SettingValue(boolean: false))]),
            expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 2)
        )
        XCTAssertFalse(explicitFalse.verificationPolicy.verifyFileSizePreference)
        XCTAssertFalse(explicitFalse.shouldVerifyFileSize(expectedSizeAvailable: true))
        let explicitTrue = try M08GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 4, settings: [fixture.setting("SET-086", SettingValue(boolean: true))]),
            expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 4)
        )
        XCTAssertTrue(explicitTrue.verificationPolicy.verifyFileSizePreference)
        XCTAssertTrue(explicitTrue.shouldVerifyFileSize(expectedSizeAvailable: true))
        XCTAssertFalse(explicitTrue.shouldVerifyFileSize(expectedSizeAvailable: false))

        let permissiveChecks = try M08GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 3, settings: [
                fixture.setting("SET-082", SettingValue(boolean: false)),
                fixture.setting("SET-083", SettingValue(boolean: false)),
                fixture.setting("SET-084", SettingValue(boolean: false)),
                fixture.setting("SET-085", SettingValue(boolean: false)),
                fixture.setting("SET-087", SettingValue(boolean: true))
            ]),
            expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 3)
        )
        XCTAssertTrue(permissiveChecks.verificationPolicy.appVerificationDisabled)
        XCTAssertTrue(permissiveChecks.verificationPolicy.mandatoryStructuralSafetyEnabled)
        XCTAssertFalse(permissiveChecks.verificationPolicy.verifyBundleIdentifier)
        XCTAssertFalse(permissiveChecks.verificationPolicy.verifyFileSizePreference)
        XCTAssertFalse(permissiveChecks.shouldVerifyFileSize(expectedSizeAvailable: true))
    }

    func testSET086PresenceChangesAffectNextOperationEvenWhenResolvedValueIsEqual() throws {
        let fixture = try M08Fixture()
        let schema = try M08Settings.configurationSchema()
        let definitions = Dictionary(uniqueKeysWithValues: schema.registry.descriptors.map { ($0.id, $0.definition) })
        let id = try SettingID("SET-086")
        let identity = SettingIdentity(id: id, scope: fixture.globalScope)
        let now = Date()
        let transitions: [(String, Bool?, Bool?)] = [
            ("A absent to explicit false", nil, false),
            ("B explicit false to absent", false, nil),
            ("C absent to explicit true", nil, true),
            ("D explicit true to absent", true, nil),
            ("E explicit false to explicit false", false, false),
            ("F explicit true to explicit true", true, true),
            ("G explicit false to explicit true", false, true),
            ("H explicit true to explicit false", true, false),
            ("I reset while already absent", nil, nil)
        ]

        for (index, transition) in transitions.enumerated() {
            for appVerificationDisabled in [false, true] {
                let revision = UInt64(100 + (index * 2) + (appVerificationDisabled ? 1 : 0))
                var rows = schema.registry.descriptors.compactMap { descriptor -> ConfigurationSetting? in
                    guard descriptor.id != id,
                          descriptor.materializesDefault(in: .global),
                          case .value(let value) = descriptor.effectiveDefault else { return nil }
                    return ConfigurationSetting(
                        identity: SettingIdentity(id: descriptor.id, scope: fixture.globalScope),
                        value: value,
                        businessOwner: descriptor.businessOwner
                    )
                }
                if let currentValue = transition.1 {
                    rows.append(try fixture.setting("SET-086", SettingValue(boolean: currentValue)))
                }
                if appVerificationDisabled {
                    let disabledRow = try fixture.setting("SET-087", SettingValue(boolean: true))
                    if let index = rows.firstIndex(where: { $0.identity.id.rawValue == "SET-087" }) {
                        rows[index] = disabledRow
                    } else {
                        rows.append(disabledRow)
                    }
                }
                let current = try fixture.snapshot(revision: revision, settings: rows)
                let context = try FrozenContext(
                    operationID: OperationID(rawValue: M08Fixture.uuid(UInt8(index * 2 + (appVerificationDisabled ? 2 : 1)))),
                    scope: fixture.globalScope.identity,
                    configurationRevision: current.revision,
                    generations: ContextGenerations(),
                    deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
                    interactionPolicy: .foreground
                )
                let action: SettingChangeAction = transition.2.map {
                    .set(SettingValue(boolean: $0))
                } ?? .reset
                let draft = try ConfigDraft(
                    scope: fixture.globalScope,
                    baseSnapshotID: current.id,
                    context: context,
                    changes: [SettingChange(identity: identity, action: action)]
                )
                let validation = try draft.validate(
                    against: current,
                    definitions: definitions,
                    expectedRevision: current.revision.rawValue,
                    currentGenerations: ContextGenerations(),
                    at: now
                )
                let candidateEntry: SettingCandidateEntry
                if let target = transition.2 {
                    candidateEntry = try SettingCandidateEntry(identifier: "SET-086", value: .boolean(target))
                } else {
                    candidateEntry = try SettingCandidateEntry.reset("SET-086")
                }
                let candidate = try ConfigurationCandidate(
                    scope: fixture.globalScope,
                    baseSnapshotID: current.id,
                    context: context,
                    entries: [candidateEntry]
                )
                let schemaValidation = try schema.validate(
                    candidate,
                    against: current,
                    expectedRevision: current.revision.rawValue,
                    currentGenerations: ContextGenerations(),
                    at: now
                )
                let proposed = try XCTUnwrap(schemaValidation.proposedSnapshot, transition.0)
                let changed = transition.1 != transition.2
                let expectedIDs: Set<SettingID> = changed ? [id] : []
                XCTAssertTrue(validation.isValid, transition.0)
                XCTAssertTrue(schemaValidation.isValid, transition.0)
                XCTAssertEqual(validation.effectiveChangeIDs, expectedIDs, transition.0)
                XCTAssertEqual(
                    validation.affectedOwners,
                    changed ? Set([ConfigurationModule.artifacts]) : Set<ConfigurationModule>(),
                    transition.0
                )
                XCTAssertEqual(
                    validation.effects,
                    changed ? Set([ConfigurationEffect.nextOperation]) : Set<ConfigurationEffect>(),
                    transition.0
                )
                XCTAssertEqual(
                    validation.transitions,
                    changed ? Set([ConfigurationTransitionRequirement.none]) : Set<ConfigurationTransitionRequirement>(),
                    transition.0
                )
                XCTAssertEqual(validation.proposedSnapshotID?.revision.rawValue, revision + 1, transition.0)
                XCTAssertEqual(proposed.revision.rawValue, revision + 1, transition.0)
                XCTAssertEqual(proposed.setting(id)?.value.booleanValue, transition.2, transition.0)
                XCTAssertEqual(schemaValidation.diff.entries.map(\.settingID), changed ? [id] : [], transition.0)

                let before = try M08GlobalConfiguration(
                    snapshot: current,
                    expectedScope: fixture.globalScope,
                    expectedRevision: current.revision
                )
                let after = try M08GlobalConfiguration(
                    snapshot: proposed,
                    expectedScope: fixture.globalScope,
                    expectedRevision: proposed.revision
                )
                let expectedBefore = !appVerificationDisabled && (transition.1 ?? true)
                let expectedAfter = !appVerificationDisabled && (transition.2 ?? true)
                XCTAssertEqual(before.isFileSizeVerificationEnabled, transition.1 ?? false, transition.0)
                XCTAssertEqual(after.isFileSizeVerificationEnabled, transition.2 ?? false, transition.0)
                XCTAssertEqual(before.shouldVerifyFileSize(expectedSizeAvailable: true), expectedBefore, transition.0)
                XCTAssertEqual(after.shouldVerifyFileSize(expectedSizeAvailable: true), expectedAfter, transition.0)
                XCTAssertFalse(after.shouldVerifyFileSize(expectedSizeAvailable: false), transition.0)
                XCTAssertTrue(after.verificationPolicy.mandatoryStructuralSafetyEnabled, transition.0)
                XCTAssertEqual(before.revision.rawValue, revision, "A historical projection retains its revision.")
                XCTAssertEqual(current.revision.rawValue, revision, "Candidate validation never mutates the base snapshot.")
            }
        }
    }

    func testArtifactPolicyCannotRemoveMandatoryLocalVerificationDimensions() throws {
        let policy = try VerificationPolicy(revision: 1)
        XCTAssertEqual(policy.requiredDimensions, VerificationDimension.mandatoryLocal)
        XCTAssertEqual(
            VerificationDimension.mandatoryLocal,
            [.structure, .codeDirectory, .resources, .cms, .entitlements, .requirements]
        )
        XCTAssertThrowsError(
            try VerificationPolicy(revision: 2, requiredDimensions: [.structure])
        )
    }

    func testAppVerificationDisabledMasksEveryOptionalVerificationPreference() throws {
        let fixture = try M08Fixture()
        for disabled in [false, true] {
            for fileSize in [Bool?.none, false, true] {
                var settings = try [
                    fixture.setting("SET-082", SettingValue(boolean: true)),
                    fixture.setting("SET-083", SettingValue(boolean: true)),
                    fixture.setting("SET-084", SettingValue(boolean: true)),
                    fixture.setting("SET-085", SettingValue(boolean: true)),
                    fixture.setting("SET-087", SettingValue(boolean: disabled))
                ]
                if let fileSize {
                    settings.append(try fixture.setting("SET-086", SettingValue(boolean: fileSize)))
                }
                let configuration = try M08GlobalConfiguration(
                    snapshot: fixture.snapshot(
                        revision: disabled ? 11 : 10,
                        settings: settings
                    ),
                    expectedScope: fixture.globalScope,
                    expectedRevision: ConfigurationRevision(rawValue: disabled ? 11 : 10)
                )
                let policy = configuration.verificationPolicy
                let shouldRunOptionalChecks = !disabled
                XCTAssertEqual(policy.verifyBundleIdentifier, shouldRunOptionalChecks)
                XCTAssertEqual(policy.verifyMinimumOSVersion, shouldRunOptionalChecks)
                XCTAssertEqual(policy.verifyAppVersion, shouldRunOptionalChecks)
                XCTAssertEqual(policy.verifyChecksum, shouldRunOptionalChecks)
                XCTAssertEqual(policy.appVerificationDisabled, disabled)
                XCTAssertEqual(policy.verifyFileSizePreference, fileSize ?? false)
                XCTAssertEqual(
                    configuration.shouldVerifyFileSize(expectedSizeAvailable: true),
                    shouldRunOptionalChecks && (fileSize ?? true)
                )
                XCTAssertFalse(configuration.shouldVerifyFileSize(expectedSizeAvailable: false))
                XCTAssertTrue(policy.mandatoryStructuralSafetyEnabled)
            }
        }
    }

    func testApplicationOwnedOverridesAreScopedImmutableAndMigratedWithoutActivation() throws {
        let fixture = try M08Fixture()
        let appScope = try fixture.applicationScope()
        let iconRef = try fixture.artifact("png")
        let plist = try M08PropertyListOverride(
            bundleIdentifier: OriginalBundleID("com.example.extension"),
            values: ["NSExtensionPointIdentifier": .string("com.example.widget"), "UIRequiredDeviceCapabilities": .array([.string("arm64")])]
        )
        let icon = try M08AlternateIconOverride(
            protectedPNG: iconRef,
            targetBundleIdentifier: EffectiveBundleID("com.example.app"),
            pixelWidth: 4096,
            pixelHeight: 4096
        )
        let state = try M08ApplicationConfiguration(
            scope: appScope, revision: ConfigurationRevision(rawValue: 9), propertyListOverrides: [plist], alternateIcon: icon
        )
        XCTAssertEqual(state.scope, appScope)
        XCTAssertEqual(state.revision.rawValue, 9)
        XCTAssertEqual(state.propertyListOverrides?.first?.bundleIdentifier.rawValue, "com.example.extension")
        XCTAssertEqual(state.alternateIcon.protectedPNG, iconRef)
        XCTAssertTrue(state.alternateIcon.hasProtectedPNGReference)
        XCTAssertEqual(plist.values["NSExtensionPointIdentifier"], .string("com.example.widget"))
        XCTAssertEqual(state.debugDescription, "M08ApplicationConfiguration(<redacted>)")
        XCTAssertThrowsError(try M08ApplicationConfiguration(
            scope: fixture.globalScope, revision: ConfigurationRevision(rawValue: 9)
        ))
        XCTAssertThrowsError(try M08AlternateIconOverride(
            protectedPNG: iconRef,
            targetBundleIdentifier: EffectiveBundleID("com.example.app"),
            pixelWidth: 4097,
            pixelHeight: 4096
        ))
        XCTAssertThrowsError(try M08ApplicationConfiguration(
            scope: fixture.catalogApplicationScope(), revision: ConfigurationRevision(rawValue: 9), alternateIcon: icon
        ))
        XCTAssertThrowsError(try M08ApplicationConfiguration(
            scope: appScope, revision: ConfigurationRevision(rawValue: 9),
            alternateIcon: try M08AlternateIconOverride(
                protectedPNG: iconRef,
                targetBundleIdentifier: EffectiveBundleID("com.example.other"),
                pixelWidth: 100,
                pixelHeight: 100
            )
        ))

        let migrated = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: appScope, revision: ConfigurationRevision(rawValue: 10), entries: [
                M08LegacyApplicationSettingEntry(
                    key: "customInfoPlistByBundleID", value: .propertyListOverrides([plist]), sourceScopeProvenance: appScope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "alternateIconURL",
                    value: .protectedPNG(
                        iconRef, targetBundleIdentifier: EffectiveBundleID("com.example.app"), pixelWidth: 100, pixelHeight: 100
                    ),
                    sourceScopeProvenance: appScope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "hasAlternateIcon", value: .boolean(true), sourceScopeProvenance: appScope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "unknownPrivateOwnerField", value: .opaque(try SettingValue(string: "hidden")), sourceScopeProvenance: appScope
                )
            ]
        )
        XCTAssertEqual(migrated.configuration.propertyListOverrides, [plist])
        XCTAssertTrue(migrated.configuration.alternateIcon.hasProtectedPNGReference)
        XCTAssertEqual(migrated.configuration.alternateIcon.protectedPNG, iconRef)
        XCTAssertEqual(migrated.unconsumedLegacyEntries.map(\.key), ["unknownPrivateOwnerField"])
        XCTAssertEqual(migrated.description, "M08ApplicationConfigurationMigration(<redacted>)")

        let migrationEntries = try [
            M08LegacyApplicationSettingEntry(
                key: "customInfoPlistByBundleID", value: .propertyListOverrides([plist]), sourceScopeProvenance: appScope
            ),
            M08LegacyApplicationSettingEntry(
                key: "alternateIconURL",
                value: .protectedPNG(
                    iconRef, targetBundleIdentifier: EffectiveBundleID("com.example.app"), pixelWidth: 100, pixelHeight: 100
                ),
                sourceScopeProvenance: appScope
            ),
            M08LegacyApplicationSettingEntry(
                key: "hasAlternateIcon", value: .boolean(true), sourceScopeProvenance: appScope
            ),
            M08LegacyApplicationSettingEntry(
                key: "unknownPrivateOwnerField", value: .opaque(try SettingValue(string: "hidden")), sourceScopeProvenance: appScope
            )
        ]
        let reversedMigration = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: appScope, revision: ConfigurationRevision(rawValue: 10),
            entries: Array(migrationEntries.reversed())
        )
        let shuffledMigration = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: appScope, revision: ConfigurationRevision(rawValue: 10),
            entries: [migrationEntries[2], migrationEntries[0], migrationEntries[3], migrationEntries[1]]
        )
        XCTAssertEqual(migrated, reversedMigration)
        XCTAssertEqual(migrated, shuffledMigration)
        XCTAssertEqual(migrated.configuration.propertyListOverrides?.map(\.bundleIdentifier.rawValue), ["com.example.extension"])

        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(1), targetScope: appScope, revision: ConfigurationRevision(rawValue: 10),
                entries: [M08LegacyApplicationSettingEntry(
                    key: "hasAlternateIcon", value: .boolean(true), sourceScopeProvenance: appScope
                )]
            )
        }

        assertFailure(.staleGeneration) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(1), targetScope: appScope, revision: ConfigurationRevision(rawValue: 10),
                entries: [M08LegacyApplicationSettingEntry(
                    key: "hasAlternateIcon", value: .boolean(true), sourceScopeProvenance: fixture.otherApplicationScope()
                )]
            )
        }
    }

    func testSET127AggregateLimitAppliesToDirectConstructionAndMigration() throws {
        let fixture = try M08Fixture()
        let scope = try fixture.applicationScope()
        let first = try M08PropertyListOverride(
            bundleIdentifier: OriginalBundleID("com.example.first"),
            values: ["Payload": .data(Data(repeating: 1, count: 600_000))]
        )
        let second = try M08PropertyListOverride(
            bundleIdentifier: OriginalBundleID("com.example.second"),
            values: ["Payload": .data(Data(repeating: 2, count: 600_000))]
        )
        XCTAssertLessThanOrEqual(first.serializedByteCount, M08Settings.maximumPropertyListSerializedBytes)
        XCTAssertLessThanOrEqual(second.serializedByteCount, M08Settings.maximumPropertyListSerializedBytes)

        assertFailure(.invalidInput) {
            _ = try M08ApplicationConfiguration(
                scope: scope,
                revision: ConfigurationRevision(rawValue: 1),
                propertyListOverrides: [first, second]
            )
        }

        let legacy = try M08LegacyApplicationSettingEntry(
            key: M08Settings.propertyListOverridesLegacyAlias,
            value: .propertyListOverrides([first, second]),
            sourceScopeProvenance: scope
        )
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(1),
                targetScope: scope,
                revision: ConfigurationRevision(rawValue: 1),
                entries: [legacy]
            )
        }
    }

    func testSET127AggregateSerializedBoundaryIsExactAndNilDiffersFromEmpty() throws {
        let fixture = try M08Fixture()
        let scope = try fixture.applicationScope()
        let noOverrides = try M08ApplicationConfiguration(
            scope: scope, revision: ConfigurationRevision(rawValue: 1)
        )
        let emptyOverrides = try M08ApplicationConfiguration(
            scope: scope, revision: ConfigurationRevision(rawValue: 1), propertyListOverrides: []
        )
        XCTAssertNil(noOverrides.propertyListOverrides)
        XCTAssertNil(noOverrides.propertyListSerializedByteCount)
        XCTAssertEqual(emptyOverrides.propertyListOverrides, [])
        XCTAssertNotNil(emptyOverrides.propertyListSerializedByteCount)

        let target = M08Settings.maximumPropertyListSerializedBytes
        var low = 0
        var high = Int(target)
        var exactPayloadBytes: Int?
        while low <= high {
            let candidateBytes = low + (high - low) / 2
            do {
                let candidate = try M08PropertyListOverride(
                    bundleIdentifier: OriginalBundleID("com.example.boundary"),
                    values: ["Payload": .data(Data(repeating: 0, count: candidateBytes))]
                )
                let count = try M08ApplicationConfiguration.serializedPropertyListOverridesByteCount(for: [candidate])
                if count == target {
                    exactPayloadBytes = candidateBytes
                    break
                }
                if count < target {
                    low = candidateBytes + 1
                } else {
                    high = candidateBytes - 1
                }
            } catch {
                high = candidateBytes - 1
            }
        }
        let exactBytes = try XCTUnwrap(exactPayloadBytes, "The binary plist payload should admit the exact accepted byte boundary.")
        let exact = try M08PropertyListOverride(
            bundleIdentifier: OriginalBundleID("com.example.boundary"),
            values: ["Payload": .data(Data(repeating: 0, count: exactBytes))]
        )
        XCTAssertEqual(
            try M08ApplicationConfiguration.serializedPropertyListOverridesByteCount(for: [exact]),
            target
        )
        let exactConfiguration = try M08ApplicationConfiguration(
            scope: scope, revision: ConfigurationRevision(rawValue: 2), propertyListOverrides: [exact]
        )
        XCTAssertEqual(exactConfiguration.propertyListSerializedByteCount, target)

        let oneByteOver = try M08PropertyListOverride(
            bundleIdentifier: OriginalBundleID("com.example.boundary"),
            values: ["Payload": .data(Data(repeating: 0, count: exactBytes + 1))]
        )
        assertFailure(.invalidInput) {
            _ = try M08ApplicationConfiguration(
                scope: scope, revision: ConfigurationRevision(rawValue: 3), propertyListOverrides: [oneByteOver]
            )
        }
    }

    func testApplicationMigrationPreservesAbsentEmptyDerivedAndUnknownOwnerValues() throws {
        let fixture = try M08Fixture()
        let scope = try fixture.applicationScope()
        let revision = ConfigurationRevision(rawValue: 31)

        let absent = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: scope, revision: revision, entries: []
        )
        XCTAssertNil(absent.configuration.propertyListOverrides)
        XCTAssertFalse(absent.configuration.alternateIcon.hasProtectedPNGReference)

        let explicitEmpty = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: scope, revision: revision, entries: [
                M08LegacyApplicationSettingEntry(
                    key: "customInfoPlistByBundleID", value: .propertyListOverrides([]), sourceScopeProvenance: scope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "hasAlternateIcon", value: .boolean(false), sourceScopeProvenance: scope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "unknown-Z", value: .opaque(SettingValue(boolean: false)), sourceScopeProvenance: scope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "unknown-A", value: .opaque(try SettingValue(string: "opaque")), sourceScopeProvenance: scope
                )
            ]
        )
        XCTAssertEqual(explicitEmpty.configuration.propertyListOverrides, [])
        XCTAssertFalse(explicitEmpty.configuration.alternateIcon.hasProtectedPNGReference)
        XCTAssertEqual(explicitEmpty.unconsumedLegacyEntries.map(\.key), ["unknown-A", "unknown-Z"])
        XCTAssertEqual(explicitEmpty.unconsumedLegacyEntries.map(\.sourceScopeProvenance), [scope, scope])

        let iconRef = try fixture.artifact("png", byteCount: 64)
        let iconOnly = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: scope, revision: revision, entries: [
                M08LegacyApplicationSettingEntry(
                    key: "alternateIconURL",
                    value: .protectedPNG(
                        iconRef,
                        targetBundleIdentifier: EffectiveBundleID("com.example.app"),
                        pixelWidth: 128,
                        pixelHeight: 128
                    ),
                    sourceScopeProvenance: scope
                )
            ]
        )
        XCTAssertTrue(iconOnly.configuration.alternateIcon.hasProtectedPNGReference)
        XCTAssertEqual(iconOnly.configuration.alternateIcon.protectedPNG, iconRef)
        XCTAssertEqual(iconOnly.configuration.revision, revision)
        XCTAssertEqual(iconOnly.configuration.scope, scope)

        let emptyAgain = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: scope, revision: revision, entries: [
                M08LegacyApplicationSettingEntry(
                    key: "customInfoPlistByBundleID", value: .propertyListOverrides([]), sourceScopeProvenance: scope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "hasAlternateIcon", value: .boolean(false), sourceScopeProvenance: scope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "unknown-A", value: .opaque(try SettingValue(string: "opaque")), sourceScopeProvenance: scope
                ),
                M08LegacyApplicationSettingEntry(
                    key: "unknown-Z", value: .opaque(SettingValue(boolean: false)), sourceScopeProvenance: scope
                )
            ]
        )
        XCTAssertEqual(explicitEmpty, emptyAgain)

        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(2), targetScope: scope, revision: revision, entries: []
            )
        }
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(1), targetScope: scope, revision: revision, entries: [
                    M08LegacyApplicationSettingEntry(
                        key: "hasAlternateIcon", value: .boolean(true), sourceScopeProvenance: scope
                    )
                ]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(1), targetScope: scope, revision: revision, entries: [
                    M08LegacyApplicationSettingEntry(
                        key: "hasAlternateIcon", value: .boolean(false), sourceScopeProvenance: scope
                    ),
                    M08LegacyApplicationSettingEntry(
                        key: "HASALTERNATEICON", value: .boolean(false), sourceScopeProvenance: scope
                    )
                ]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(1), targetScope: scope, revision: revision, entries: [
                    M08LegacyApplicationSettingEntry(
                        key: "unknown", value: .opaque(SettingValue(boolean: false)), sourceScopeProvenance: scope
                    ),
                    M08LegacyApplicationSettingEntry(
                        key: "UNKNOWN", value: .opaque(SettingValue(boolean: true)), sourceScopeProvenance: scope
                    )
                ]
            )
        }
    }

    func testApplicationUnknownCompatibilityBudgetCountsScopeProvenance() throws {
        let fixture = try M08Fixture()
        let scope = try fixture.applicationScope()
        // The application scope contains installation, device and installed-app identities.
        // Their semantic UTF-8 bytes are charged once per retained unknown entry as provenance.
        guard case .installed(let installedKey)? = scope.identity.appID else {
            return XCTFail("The fixture must identify an installed application.")
        }
        let scopeBytes = fixture.installationID.rawValue.uuidString.utf8.count
            + (scope.identity.deviceID?.rawValue.uuidString.utf8.count ?? 0)
            + installedKey.deviceID.rawValue.uuidString.utf8.count
            + installedKey.effectiveBundleID.rawValue.utf8.count
        let valueBytes = ConfigSnapshot.maximumCompatibilityBytes / 16 - 4 - scopeBytes
        XCTAssertGreaterThan(valueBytes, 0)
        let exactEntries = try (0..<16).map { index in
            try M08LegacyApplicationSettingEntry(
                key: "u\(String(format: "%03d", index))",
                value: .opaque(SettingValue(string: String(repeating: "x", count: valueBytes))),
                sourceScopeProvenance: scope
            )
        }
        let exact = try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: scope, revision: ConfigurationRevision(rawValue: 1),
            entries: exactEntries
        )
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, 16)

        var oversized = exactEntries
        oversized[0] = try M08LegacyApplicationSettingEntry(
            key: oversized[0].key,
            value: .opaque(SettingValue(string: String(repeating: "x", count: valueBytes + 1))),
            sourceScopeProvenance: scope
        )
        assertFailure(.invalidInput) {
            _ = try M08Settings.migrateApplicationConfiguration(
                sourceSchema: .version(1), targetScope: scope, revision: ConfigurationRevision(rawValue: 1),
                entries: oversized
            )
        }
    }

    func testGlobalProjectionLoadsOnlyThroughConfigurationPortAndChecksCancellation() async throws {
        let fixture = try M08Fixture()
        let snapshot = try fixture.snapshot(revision: 11)
        let port = M08ConfigurationPortStub(snapshot: snapshot)
        let projected = try await M08Settings.loadGlobalConfiguration(
            from: port, expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 11)
        )
        XCTAssertEqual(projected.revision.rawValue, 11)
        let successfulReadCount = await port.readCount()
        XCTAssertEqual(successfulReadCount, 1)

        let gatePort = M08SnapshotGatePort(snapshot: snapshot)
        let task = Task {
            try await M08Settings.loadGlobalConfiguration(
                from: gatePort, expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 11)
            )
        }
        await gatePort.waitUntilSnapshotIsRequested()
        task.cancel()
        await gatePort.releaseSnapshot()
        do {
            _ = try await task.value
            XCTFail("Cancellation after the read must prevent delivery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .cancelled)
        }
        let cancelledReadCount = await gatePort.readCount()
        let mutationCount = await gatePort.mutationCount()
        XCTAssertEqual(cancelledReadCount, 1)
        XCTAssertEqual(mutationCount, 0)
    }

    func testGlobalProjectionCancellationBeforeReadDoesNotReachConfigurationPort() async throws {
        let fixture = try M08Fixture()
        let snapshot = try fixture.snapshot(revision: 12)
        let port = M08ConfigurationPortStub(snapshot: snapshot)
        let gate = M08TaskStartGate()
        let task = Task {
            await gate.wait()
            return try await M08Settings.loadGlobalConfiguration(
                from: port, expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 12)
            )
        }
        await gate.waitUntilRegistered()
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("Cancellation before the read must prevent projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .cancelled)
        }
        let readCount = await port.readCount()
        XCTAssertEqual(readCount, 0)
    }

    func testPropertyListValuesEnforceTypedDepthAndSerializedByteBounds() throws {
        let bundleID = OriginalBundleID("com.example.app")
        let bounded = try M08PropertyListOverride(bundleIdentifier: bundleID, values: [
            "CFBundleIdentifier": .string("com.example.app"),
            "Count": .integer(4),
            "Enabled": .boolean(false),
            "Nested": .dictionary(["Date": .date(Date(timeIntervalSinceReferenceDate: 0)), "Blob": .data(Data([1, 2, 3]))])
        ])
        XCTAssertGreaterThan(bounded.serializedByteCount, 0)
        XCTAssertLessThanOrEqual(bounded.serializedByteCount, M08Settings.maximumPropertyListSerializedBytes)
        XCTAssertEqual(bounded.values["CFBundleIdentifier"], .string("com.example.app"), "Plan validation owns reserved identity keys.")

        var withinDepth: M08PropertyListValue = .string("ok")
        for _ in 0..<62 { withinDepth = .array([withinDepth]) }
        XCTAssertNoThrow(try M08PropertyListOverride(bundleIdentifier: bundleID, values: ["Nested": withinDepth]))

        var overDepth: M08PropertyListValue = .string("too deep")
        for _ in 0..<63 { overDepth = .array([overDepth]) }
        XCTAssertThrowsError(try M08PropertyListOverride(bundleIdentifier: bundleID, values: ["Nested": overDepth]))
        XCTAssertThrowsError(try M08PropertyListOverride(bundleIdentifier: bundleID, values: ["Number": .real(.infinity)]))
        XCTAssertThrowsError(try M08PropertyListOverride(
            bundleIdentifier: bundleID,
            values: ["Large": .data(Data(repeating: 0, count: Int(M08Settings.maximumPropertyListSerializedBytes)))]
        ))
    }

    func testPropertyListResourceValidatorCountsAggregateNodesAndSemanticBytes() throws {
        let small = M08PropertyListValue.dictionary(["A": .array([.string("")])])
        let exactSmall = try small.validateResourceBounds(maximumStructuralNodes: 4)
        XCTAssertEqual(exactSmall.structuralNodes, 4)
        XCTAssertThrowsError(try small.validateResourceBounds(maximumStructuralNodes: 3))

        let maximumNodes = ArchivePolicy.maximumEntries
        let exactNodeValue = M08PropertyListValue.dictionary([
            "A": .array(Array(repeating: .string(""), count: Int(maximumNodes) - 3))
        ])
        XCTAssertEqual(
            try exactNodeValue.validateResourceBounds(maximumStructuralNodes: maximumNodes).structuralNodes,
            maximumNodes
        )
        let overNodeValue = M08PropertyListValue.dictionary([
            "A": .array(Array(repeating: .string(""), count: Int(maximumNodes) - 2))
        ])
        XCTAssertThrowsError(try overNodeValue.validateResourceBounds(maximumStructuralNodes: maximumNodes))

        let maximumSemanticBytes = M08Settings.maximumPropertyListSerializedBytes
        let exactSemanticValue = M08PropertyListValue.dictionary([
            "K": .string(String(repeating: "x", count: Int(maximumSemanticBytes) - 9))
        ])
        XCTAssertEqual(
            try exactSemanticValue.validateResourceBounds(maximumSemanticBytes: maximumSemanticBytes).semanticBytes,
            maximumSemanticBytes
        )
        let overSemanticValue = M08PropertyListValue.dictionary([
            "K": .string(String(repeating: "x", count: Int(maximumSemanticBytes) - 8))
        ])
        XCTAssertThrowsError(try overSemanticValue.validateResourceBounds(maximumSemanticBytes: maximumSemanticBytes))

        let multibyte = try M08PropertyListValue.dictionary(["é": .string("界")])
            .validateResourceBounds()
        XCTAssertEqual(multibyte.semanticBytes, 13)
    }

    func testAlternateIconReferencePresenceAndValidationMatchInstalledApplication() throws {
        let fixture = try M08Fixture()
        let scope = try fixture.applicationScope()
        let exactRef = try fixture.artifact("png", byteCount: M08Settings.maximumAlternateIconBytes)
        let icon = try M08AlternateIconOverride(
            protectedPNG: exactRef,
            targetBundleIdentifier: EffectiveBundleID("com.example.app"),
            pixelWidth: 4096,
            pixelHeight: 4096
        )
        XCTAssertTrue(icon.hasProtectedPNGReference)
        XCTAssertFalse(try M08AlternateIconOverride().hasProtectedPNGReference)
        XCTAssertNoThrow(try M08ApplicationConfiguration(
            scope: scope, revision: ConfigurationRevision(rawValue: 1), alternateIcon: icon
        ))

        let tooLarge = try fixture.artifact("png", byteCount: M08Settings.maximumAlternateIconBytes + 1)
        XCTAssertThrowsError(try M08AlternateIconOverride(
            protectedPNG: tooLarge,
            targetBundleIdentifier: EffectiveBundleID("com.example.app"),
            pixelWidth: 1,
            pixelHeight: 1
        ))
        XCTAssertThrowsError(try M08AlternateIconOverride(
            protectedPNG: try fixture.artifact("png", includeManifest: false),
            targetBundleIdentifier: EffectiveBundleID("com.example.app"),
            pixelWidth: 1,
            pixelHeight: 1
        ))
        XCTAssertThrowsError(try M08AlternateIconOverride(
            protectedPNG: fixture.artifact("jpeg"),
            targetBundleIdentifier: EffectiveBundleID("com.example.app"),
            pixelWidth: 1,
            pixelHeight: 1
        ))
        XCTAssertThrowsError(try M08AlternateIconOverride(
            protectedPNG: fixture.artifact("png"),
            targetBundleIdentifier: EffectiveBundleID("malformed-bundle-id"),
            pixelWidth: 1,
            pixelHeight: 1
        ))
    }

    func testFailureAndOwnerValuesRedactPrivateIdentifiersAndPayloads() throws {
        let fixture = try M08Fixture()
        let privateScope = try SettingScope(installationID: fixture.installationID)
        let invalid = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-039"), scope: privateScope),
            value: try SettingValue(string: "M08_PRIVATE_SENTINEL"), businessOwner: .artifacts
        )
        XCTAssertThrowsError(try M08GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 2, settings: [invalid]), expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 2)
        )) { error in
            let failure = error as? Failure
            XCTAssertEqual(failure?.classification.code, .invalidInput)
            XCTAssertFalse(String(describing: error).contains("M08_PRIVATE_SENTINEL"))
            XCTAssertFalse(String(reflecting: error).contains("M08_PRIVATE_SENTINEL"))
        }
        let raw = try M08LegacySettingEntry(key: "M08_PRIVATE_KEY_SENTINEL", value: SettingValue(string: "M08_PRIVATE_VALUE_SENTINEL"))
        for value in [String(describing: raw), String(reflecting: raw)] {
            XCTAssertFalse(value.contains("M08_PRIVATE_KEY_SENTINEL"))
            XCTAssertFalse(value.contains("M08_PRIVATE_VALUE_SENTINEL"))
        }
        let migration = try M08Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: [raw]
        )
        for value in [String(describing: migration), String(reflecting: migration)] {
            XCTAssertFalse(value.contains("M08_PRIVATE_KEY_SENTINEL"))
            XCTAssertFalse(value.contains("M08_PRIVATE_VALUE_SENTINEL"))
        }

        let ownerScope = try SettingScope(
            installationID: fixture.installationID,
            deviceID: DeviceID(rawValue: M08Fixture.uuid(44)),
            appID: .installed(InstalledApplicationKey(
                deviceID: DeviceID(rawValue: M08Fixture.uuid(44)),
                effectiveBundleID: EffectiveBundleID("com.private.owner-sentinel")
            ))
        )
        let wrongOwnerScope = try fixture.otherApplicationScope()
        let ownerKey = "M08_OWNER_KEY_SENTINEL"
        let ownerValue = "M08_OWNER_VALUE_SENTINEL"
        let secretScopeIdentifier = "com.private.owner-sentinel"
        let badOwnerEntry = try M08LegacyApplicationSettingEntry(
            key: ownerKey,
            value: .opaque(try SettingValue(string: ownerValue)),
            sourceScopeProvenance: wrongOwnerScope
        )
        XCTAssertThrowsError(try M08Settings.migrateApplicationConfiguration(
            sourceSchema: .version(1), targetScope: ownerScope, revision: ConfigurationRevision(rawValue: 1),
            entries: [badOwnerEntry]
        )) { error in
            XCTAssertEqual((error as? Failure)?.classification.code, .staleGeneration)
            for representation in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(representation.contains(ownerKey))
                XCTAssertFalse(representation.contains(ownerValue))
                XCTAssertFalse(representation.contains(secretScopeIdentifier))
            }
        }

        let privatePlist = try M08PropertyListOverride(
            bundleIdentifier: OriginalBundleID("com.private.payload-sentinel"),
            values: ["M08_PRIVATE_PLIST_KEY_SENTINEL": .string("M08_PRIVATE_PLIST_VALUE_SENTINEL")]
        )
        let privateIcon = try M08AlternateIconOverride(
            protectedPNG: fixture.artifact("png"),
            targetBundleIdentifier: EffectiveBundleID("com.private.owner-sentinel"),
            pixelWidth: 64,
            pixelHeight: 64
        )
        let privateConfiguration = try M08ApplicationConfiguration(
            scope: ownerScope,
            revision: ConfigurationRevision(rawValue: 2),
            propertyListOverrides: [privatePlist],
            alternateIcon: privateIcon
        )
        for representation in [String(describing: privateConfiguration), String(reflecting: privateConfiguration),
                               String(describing: privatePlist), String(reflecting: privatePlist),
                               String(describing: privateIcon), String(reflecting: privateIcon)] {
            XCTAssertFalse(representation.contains("com.private.payload-sentinel"))
            XCTAssertFalse(representation.contains("M08_PRIVATE_PLIST_KEY_SENTINEL"))
            XCTAssertFalse(representation.contains("M08_PRIVATE_PLIST_VALUE_SENTINEL"))
            XCTAssertFalse(representation.contains("com.private.owner-sentinel"))
        }
    }

    private func assertFailure(
        _ expected: FailureCode,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual((error as? Failure)?.classification.code, expected, file: file, line: line)
        }
    }
}

private struct M08Fixture {
    let installationID: InstallationID
    let globalScope: SettingScope
    let deviceScope: SettingScope
    let otherGlobalScope: SettingScope

    init() throws {
        installationID = InstallationID(rawValue: Self.uuid(1))
        globalScope = try SettingScope(installationID: installationID)
        deviceScope = try SettingScope(installationID: installationID, deviceID: DeviceID(rawValue: Self.uuid(2)))
        otherGlobalScope = try SettingScope(installationID: InstallationID(rawValue: Self.uuid(3)))
    }

    func applicationScope() throws -> SettingScope {
        let device = DeviceID(rawValue: Self.uuid(4))
        let app = ApplicationScopeID.installed(InstalledApplicationKey(
            deviceID: device, effectiveBundleID: EffectiveBundleID("com.example.app")
        ))
        return try SettingScope(installationID: installationID, deviceID: device, appID: app)
    }

    func catalogApplicationScope() throws -> SettingScope {
        let sourceID = SourceID(rawValue: Self.uuid(9))
        return try SettingScope(
            installationID: installationID,
            appID: .catalog(SourceApplicationKey(sourceID: sourceID, originalBundleID: OriginalBundleID("com.example.app"))),
            sourceID: sourceID
        )
    }

    func otherApplicationScope() throws -> SettingScope {
        let installation = InstallationID(rawValue: Self.uuid(5))
        let device = DeviceID(rawValue: Self.uuid(6))
        let app = ApplicationScopeID.installed(InstalledApplicationKey(
            deviceID: device, effectiveBundleID: EffectiveBundleID("com.example.app")
        ))
        return try SettingScope(installationID: installation, deviceID: device, appID: app)
    }

    func snapshot(
        revision: UInt64,
        schemaVersion: UInt32 = SettingSchema.v1Version,
        settings: [ConfigurationSetting] = []
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: globalScope.identity, schemaVersion: schemaVersion,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: globalScope,
            settings: settings
        )
    }

    func setting(_ id: String, _ value: SettingValue) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(id), scope: globalScope),
            value: value,
            businessOwner: .artifacts
        )
    }

    func validValue(for id: String) throws -> SettingValue {
        switch id {
        case "SET-039", "SET-044", "SET-052", "SET-086": SettingValue(boolean: true)
        case "SET-051", "SET-082", "SET-083", "SET-084", "SET-085": SettingValue(boolean: false)
        case "SET-087": SettingValue(boolean: true)
        case "SET-048": try SettingValue(string: "remove-all")
        case "SET-049": try SettingValue(string: "url")
        default: throw Failure(classification: FailureClassification(
            domain: .configuration, code: .invalidInput, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none
        ))
        }
    }

    func artifact(_ kind: String, byteCount: UInt64 = 32, includeManifest: Bool = true) throws -> ArtifactRef {
        let digest = try SHA256Digest(hex: String(repeating: kind == "png" ? "b" : "a", count: 64))
        return try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(kind)),
            byteCount: byteCount,
            manifestID: includeManifest ? ManifestID(digest: digest) : nil,
            storageReferenceID: Self.uuid(kind == "png" ? 7 : 8)
        )
    }

    static func uuid(_ tail: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, tail))
    }
}

private actor M08ConfigurationPortStub: ConfigurationPort {
    private var value: ConfigSnapshot
    private var reads = 0

    init(snapshot: ConfigSnapshot) { value = snapshot }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        reads += 1
        return value
    }

    func readCount() -> Int { reads }
    func replaceSnapshot(_ snapshot: ConfigSnapshot) { value = snapshot }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CancellationError() }
}

private actor M08SnapshotGatePort: ConfigurationPort {
    private let value: ConfigSnapshot
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var reads = 0
    private var mutations = 0

    init(snapshot: ConfigSnapshot) { value = snapshot }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        reads += 1
        await withCheckedContinuation { parked in
            continuation = parked
            waiter?.resume()
            waiter = nil
        }
        return value
    }

    func waitUntilSnapshotIsRequested() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func releaseSnapshot() {
        continuation?.resume()
        continuation = nil
    }

    func readCount() -> Int { reads }
    func mutationCount() -> Int { mutations }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { mutations += 1; throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { mutations += 1; throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { mutations += 1; throw CancellationError() }
}

private actor M08TaskStartGate {
    private var released = false
    private var hasRegistered = false
    private var waitContinuation: CheckedContinuation<Void, Never>?
    private var registrationContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        hasRegistered = true
        registrationContinuation?.resume()
        registrationContinuation = nil
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waitContinuation = continuation
        }
    }

    func waitUntilRegistered() async {
        guard !hasRegistered else { return }
        await withCheckedContinuation { continuation in
            registrationContinuation = continuation
        }
    }

    func release() {
        released = true
        waitContinuation?.resume()
        waitContinuation = nil
    }
}
