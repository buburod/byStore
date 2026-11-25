import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0017Tests: XCTestCase {
    func testExactThreeSettingContractsAndM02OwnershipBoundary() throws {
        let configuration = try M06Settings.configurationDescriptors()
        XCTAssertEqual(configuration.map { $0.id.rawValue }, [M06Settings.keepSigningCertificatesAfterLogoutSettingID])

        let retention = try XCTUnwrap(configuration.first)
        XCTAssertEqual(retention.aliases, ["keepSigningCertsAfterLogout"])
        XCTAssertEqual(retention.valueKind, .boolean)
        XCTAssertEqual(retention.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(retention.acceptedOverride, .absent)
        XCTAssertTrue(retention.materializeDefaultInSnapshot)
        XCTAssertEqual(retention.definition.allowedValues, [SettingValue(boolean: false), SettingValue(boolean: true)])
        XCTAssertEqual(retention.businessOwner, .signingIdentities)
        XCTAssertEqual(retention.writer, .configuration)
        XCTAssertEqual(retention.scopes, [.account])
        XCTAssertEqual(retention.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(retention.definition.effect, .nextOperation)
        XCTAssertEqual(retention.definition.transition, .none)
        XCTAssertTrue(retention.isSensitive)

        let owner = try M06Settings.ownerStateDescriptors()
        XCTAssertEqual(owner.map { $0.id.rawValue }, ["SET-108", "SET-109"])
        XCTAssertEqual(owner[0].legacyKey, "importedCertificateSerials")
        XCTAssertEqual(owner[0].valueKind, .stringList)
        XCTAssertEqual(owner[0].defaultValue, .value(try SettingValue(stringList: [])))
        XCTAssertEqual(owner[0].scope, .accountTeam)
        XCTAssertEqual(owner[1].legacyKey, "certMetadata_")
        XCTAssertEqual(owner[1].valueKind, .stringMap)
        XCTAssertEqual(owner[1].defaultValue, .absent)
        XCTAssertEqual(owner[1].scope, .accountTeamCertificate)
        XCTAssertTrue(owner.allSatisfy {
            $0.owner == .signingIdentities
                && $0.writer == .signingIdentities
                && $0.storage == .scopedOwnerDatabase
                && $0.privacy == .privateMetadata
                && $0.migration == .ownerReconstruction
                && $0.effect == .ownerManaged
                && $0.transition == .none
        })

        let registry = try M06Settings.configurationRegistry()
        XCTAssertEqual(registry.descriptors.map { $0.id.rawValue }, ["SET-061"])
        XCTAssertNil(registry.descriptor(for: try SettingID("SET-108")))
        XCTAssertNil(registry.descriptor(for: try SettingID("SET-109")))
    }

    func testRetentionProjectionResolvesDefaultAndExplicitValuesAtExactRevision() throws {
        let fixture = try M06Fixture()
        let defaultSnapshot = try fixture.snapshot(revision: 4, settings: [])
        let defaultProjection = try M06AccountConfiguration(
            snapshot: defaultSnapshot,
            expectedScope: fixture.accountScope,
            expectedRevision: ConfigurationRevision(rawValue: 4)
        )
        XCTAssertTrue(defaultProjection.keepSigningCertificatesAfterLogout)
        XCTAssertEqual(defaultProjection.revision.rawValue, 4)

        for value in [false, true] {
            let setting = try fixture.retentionSetting(value: value)
            let snapshot = try fixture.snapshot(revision: 5, settings: [setting])
            let projection = try M06AccountConfiguration(
                snapshot: snapshot,
                expectedScope: fixture.accountScope,
                expectedRevision: ConfigurationRevision(rawValue: 5)
            )
            XCTAssertEqual(projection.keepSigningCertificatesAfterLogout, value)
            XCTAssertEqual(projection.revision.rawValue, 5)
        }
    }

    func testRetentionDescriptorRejectsWrongScopeAndWrongType() throws {
        let descriptor = try XCTUnwrap(M06Settings.configurationDescriptors().first)
        let fixture = try M06Fixture()
        let wrongScope = SettingChange(
            identity: SettingIdentity(id: descriptor.id, scope: fixture.teamScope),
            action: .set(SettingValue(boolean: true))
        )
        XCTAssertEqual(descriptor.definition.accepts(wrongScope), .wrongScope)

        let wrongType = SettingChange(
            identity: SettingIdentity(id: descriptor.id, scope: fixture.accountScope),
            action: .set(try SettingValue(string: "true"))
        )
        XCTAssertEqual(descriptor.definition.accepts(wrongType), .wrongValueType)

        let snapshot = try fixture.snapshot(revision: 1, settings: [
            ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: fixture.accountScope),
                value: try SettingValue(string: "true"),
                businessOwner: .signingIdentities
            )
        ])
        XCTAssertThrowsError(try M06AccountConfiguration(
            snapshot: snapshot,
            expectedScope: fixture.accountScope,
            expectedRevision: ConfigurationRevision(rawValue: 1)
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testRetentionProjectionRejectsStaleScopeRevisionSchemaAndOwner() throws {
        let fixture = try M06Fixture()
        let current = try fixture.snapshot(revision: 7, settings: [try fixture.retentionSetting(value: false)])
        XCTAssertThrowsError(try M06AccountConfiguration(
            snapshot: current,
            expectedScope: fixture.teamScope,
            expectedRevision: ConfigurationRevision(rawValue: 7)
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
        XCTAssertThrowsError(try M06AccountConfiguration(
            snapshot: current,
            expectedScope: fixture.accountScope,
            expectedRevision: ConfigurationRevision(rawValue: 6)
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        let wrongSchema = try fixture.snapshot(revision: 7, schemaVersion: 2, settings: [])
        XCTAssertThrowsError(try M06AccountConfiguration(
            snapshot: wrongSchema,
            expectedScope: fixture.accountScope,
            expectedRevision: ConfigurationRevision(rawValue: 7)
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        let wrongOwner = try fixture.snapshot(revision: 7, settings: [
            ConfigurationSetting(
                identity: SettingIdentity(id: SettingID("SET-061"), scope: fixture.accountScope),
                value: SettingValue(boolean: false),
                businessOwner: .accounts
            )
        ])
        XCTAssertThrowsError(try M06AccountConfiguration(
            snapshot: wrongOwner,
            expectedScope: fixture.accountScope,
            expectedRevision: ConfigurationRevision(rawValue: 7)
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testConfigurationMigrationRequiresExactAccountProvenance() throws {
        let fixture = try M06Fixture()
        let provenance = try M06LegacyScopeProvenance(scope: fixture.accountScope.identity)
        let migrated = try M06Settings.migrateConfiguration(
            [try M06LegacySettingEntry(key: "keepSigningCertsAfterLogout", value: SettingValue(boolean: false), sourceScopeProvenance: provenance)],
            sourceSchema: .version(SettingSchema.v1Version),
            accountScope: fixture.accountScope
        )
        XCTAssertEqual(migrated.settings.count, 1)
        XCTAssertEqual(migrated.settings[0].identity.id.rawValue, "SET-061")
        XCTAssertEqual(migrated.settings[0].identity.scope, fixture.accountScope)
        XCTAssertEqual(migrated.settings[0].businessOwner, .signingIdentities)
        XCTAssertEqual(migrated.settings[0].value.booleanValue, false)
        XCTAssertTrue(migrated.unconsumedLegacyEntries.isEmpty)

        let unscoped = try M06Settings.migrateConfiguration(
            [try M06LegacySettingEntry(key: "keepSigningCertsAfterLogout", value: SettingValue(boolean: true))],
            sourceSchema: .unversionedUserDefaults,
            accountScope: fixture.accountScope
        )
        XCTAssertTrue(unscoped.settings.isEmpty)
        XCTAssertEqual(unscoped.unconsumedLegacyEntries.map(\.key), ["keepSigningCertsAfterLogout"])

        let missingProvenance = try M06Settings.migrateConfiguration(
            [try M06LegacySettingEntry(key: "SET-061", value: SettingValue(boolean: false))],
            sourceSchema: .version(SettingSchema.v1Version),
            accountScope: fixture.accountScope
        )
        XCTAssertTrue(missingProvenance.settings.isEmpty)
        XCTAssertEqual(missingProvenance.unconsumedLegacyEntries.map(\.key), ["SET-061"])
    }

    func testConfigurationMigrationRejectsConflictsWrongTypesVersionsAndScopes() throws {
        let fixture = try M06Fixture()
        let provenance = try M06LegacyScopeProvenance(scope: fixture.accountScope.identity)
        let alias = try M06LegacySettingEntry(key: "keepSigningCertsAfterLogout", value: SettingValue(boolean: true), sourceScopeProvenance: provenance)
        let canonical = try M06LegacySettingEntry(key: "SET-061", value: SettingValue(boolean: false), sourceScopeProvenance: provenance)
        XCTAssertThrowsError(try M06Settings.migrateConfiguration(
            [alias, canonical], sourceSchema: .version(1), accountScope: fixture.accountScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        XCTAssertThrowsError(try M06Settings.migrateConfiguration(
            [try M06LegacySettingEntry(key: "SET-061", value: try SettingValue(string: "true"), sourceScopeProvenance: provenance)],
            sourceSchema: .version(1), accountScope: fixture.accountScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        XCTAssertThrowsError(try M06Settings.migrateConfiguration(
            [], sourceSchema: .version(99), accountScope: fixture.accountScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        let other = try M06Fixture(otherAccount: true)
        let otherProvenance = try M06LegacyScopeProvenance(scope: other.accountScope.identity)
        XCTAssertThrowsError(try M06Settings.migrateConfiguration(
            [try M06LegacySettingEntry(key: "SET-061", value: SettingValue(boolean: true), sourceScopeProvenance: otherProvenance)],
            sourceSchema: .version(1), accountScope: fixture.accountScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        let duplicate = try M06LegacySettingEntry(key: "future-private-key", value: try SettingValue(string: "private"))
        XCTAssertThrowsError(try M06Settings.migrateConfiguration(
            [duplicate, duplicate], sourceSchema: .version(1), accountScope: fixture.accountScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testConfigurationMigrationIsOrderIndependentAndPreservesUnknownEntries() throws {
        let fixture = try M06Fixture()
        let provenance = try M06LegacyScopeProvenance(scope: fixture.accountScope.identity)
        let inputs = [
            try M06LegacySettingEntry(key: "SET-061", value: SettingValue(boolean: false), sourceScopeProvenance: provenance),
            try M06LegacySettingEntry(key: "opaque-z", value: try SettingValue(string: "z")),
            try M06LegacySettingEntry(key: "opaque-a", value: try SettingValue(string: "a"))
        ]
        let expected = try M06Settings.migrateConfiguration(inputs, sourceSchema: .version(1), accountScope: fixture.accountScope)
        let reversed = try M06Settings.migrateConfiguration(Array(inputs.reversed()), sourceSchema: .version(1), accountScope: fixture.accountScope)
        let shuffled = try M06Settings.migrateConfiguration([inputs[1], inputs[0], inputs[2]], sourceSchema: .version(1), accountScope: fixture.accountScope)
        XCTAssertEqual(expected, reversed)
        XCTAssertEqual(expected, shuffled)
        XCTAssertEqual(expected.unconsumedLegacyEntries.map(\.key), ["opaque-a", "opaque-z"])
        XCTAssertEqual(try M06Settings.migrateConfiguration(inputs, sourceSchema: .version(1), accountScope: fixture.accountScope), expected)
    }

    func testOwnerDescriptorsStayOutOfCFGAndOwnerMigrationReconstructsOnlyScopedHints() throws {
        let fixture = try M06Fixture()
        let certID = try fixture.certificateID(byte: 1)
        let provenance = try M06LegacyScopeProvenance(scope: fixture.teamScope.identity, certificateID: certID)
        let metadata = try SettingStringMap(entries: [
            try SettingMapEntry(key: "name", value: "Private Display Name"),
            try SettingMapEntry(key: "serialNumber", value: "SERIAL-A")
        ])
        let entries = [
            try M06LegacySettingEntry(key: "importedCertificateSerials", value: SettingValue(stringList: ["SERIAL-A", "SERIAL-B"]),
                                      sourceScopeProvenance: try M06LegacyScopeProvenance(scope: fixture.teamScope.identity)),
            try M06LegacySettingEntry(key: "certMetadata_SERIAL-A", value: SettingValue(stringMap: metadata), sourceScopeProvenance: provenance),
            try M06LegacySettingEntry(key: "unknown-owner-setting", value: try SettingValue(string: "opaque"))
        ]
        let migration = try M06Settings.migrateOwnerState(entries, sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope)
        XCTAssertEqual(migration.schemaVersion, 1)
        XCTAssertTrue(migration.requiresOwnerReconstruction)
        XCTAssertEqual(migration.serialIndexHint?.serialNumbers, ["SERIAL-A", "SERIAL-B"])
        XCTAssertEqual(migration.serialIndexHint?.requiresCertificateIdentityReconstruction, true)
        XCTAssertEqual(migration.certificateMetadataHints.count, 1)
        XCTAssertEqual(migration.certificateMetadataHints[0].certificateID, certID)
        XCTAssertEqual(migration.certificateMetadataHints[0].serialNumber, "SERIAL-A")
        XCTAssertTrue(migration.certificateMetadataHints[0].requiresCurrentIdentityInspection)
        XCTAssertEqual(migration.unconsumedLegacyEntries.map(\.key), ["unknown-owner-setting"])

        let installationScoped = try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "importedCertificateSerials", value: SettingValue(stringList: ["SERIAL-A"]))],
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.certificateOwnerScope
        )
        XCTAssertNil(installationScoped.serialIndexHint)
        XCTAssertTrue(installationScoped.certificateMetadataHints.isEmpty)
        XCTAssertEqual(installationScoped.unconsumedLegacyEntries.map(\.key), ["importedCertificateSerials"])
        XCTAssertTrue(installationScoped.requiresOwnerReconstruction)
    }

    func testOwnerMigrationRejectsMalformedConflictingAndStaleInputsWithoutPartialHints() throws {
        let fixture = try M06Fixture()
        let certID = try fixture.certificateID(byte: 2)
        let provenance = try M06LegacyScopeProvenance(scope: fixture.teamScope.identity, certificateID: certID)

        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "importedCertificateSerials", value: try SettingValue(string: "SERIAL-A"))],
            sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "importedCertificateSerials", value: SettingValue(stringList: ["A", "A"]), sourceScopeProvenance: try M06LegacyScopeProvenance(scope: fixture.teamScope.identity))],
            sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "importedCertificateSerials", value: SettingValue(stringList: ["A", "B", "A"]), sourceScopeProvenance: try M06LegacyScopeProvenance(scope: fixture.teamScope.identity))],
            sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        let mismatchedMetadata = try SettingStringMap(entries: [try SettingMapEntry(key: "serialNumber", value: "OTHER")])
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "certMetadata_SERIAL-A", value: SettingValue(stringMap: mismatchedMetadata), sourceScopeProvenance: provenance)],
            sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [], sourceSchema: .version(2), targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        let other = try M06Fixture(otherTeam: true)
        let wrongProvenance = try M06LegacyScopeProvenance(scope: other.teamScope.identity)
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "importedCertificateSerials", value: SettingValue(stringList: ["SERIAL-A"]), sourceScopeProvenance: wrongProvenance)],
            sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        let unknownFields = try SettingStringMap(entries: [try SettingMapEntry(key: "privateFutureField", value: "sentinel")])
        let preserved = try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "certMetadata_SERIAL-X", value: SettingValue(stringMap: unknownFields), sourceScopeProvenance: provenance)],
            sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )
        XCTAssertTrue(preserved.certificateMetadataHints.isEmpty)
        XCTAssertEqual(preserved.unconsumedLegacyEntries.map(\.key), ["certMetadata_SERIAL-X"])
    }

    func testOwnerMigrationRejectsCrossInstallationAndDuplicateOpaqueKeys() throws {
        let destination = try M06Fixture()
        let otherInstallation = try M06Fixture(otherInstallation: true)
        let mismatchedProvenance = try M06LegacyScopeProvenance(scope: otherInstallation.teamScope.identity)
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "importedCertificateSerials",
                value: SettingValue(stringList: ["SERIAL-A"]),
                sourceScopeProvenance: mismatchedProvenance
            )],
            sourceSchema: .version(1),
            targetScope: destination.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        let opaque = try M06LegacySettingEntry(key: "opaque-private", value: try SettingValue(string: "payload"))
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [opaque, opaque],
            sourceSchema: .version(1),
            targetScope: destination.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testOwnerMigrationRejectsConflictingSerialAliasesForOneCertificate() throws {
        let fixture = try M06Fixture()
        let certificateID = try fixture.certificateID(byte: 10)
        let provenance = try M06LegacyScopeProvenance(
            scope: fixture.teamScope.identity,
            certificateID: certificateID
        )
        let firstMetadata = try SettingStringMap(entries: [try SettingMapEntry(key: "serialNumber", value: "SERIAL-A")])
        let secondMetadata = try SettingStringMap(entries: [try SettingMapEntry(key: "serialNumber", value: "SERIAL-B")])

        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [
                try M06LegacySettingEntry(key: "certMetadata_SERIAL-A", value: SettingValue(stringMap: firstMetadata), sourceScopeProvenance: provenance),
                try M06LegacySettingEntry(key: "certMetadata_SERIAL-B", value: SettingValue(stringMap: secondMetadata), sourceScopeProvenance: provenance)
            ],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testSET109UnknownFieldsDoNotBypassScopeAndFormatValidation() throws {
        let destination = try M06Fixture()
        let otherTeam = try M06Fixture(otherTeam: true)
        let certificateID = try destination.certificateID(byte: 14)
        let mismatchedProvenance = try M06LegacyScopeProvenance(
            scope: otherTeam.teamScope.identity,
            certificateID: certificateID
        )
        let knownMetadata = try SettingStringMap(entries: [
            try SettingMapEntry(key: "name", value: "private-name")
        ])
        let metadataWithUnknownField = try SettingStringMap(entries: [
            try SettingMapEntry(key: "name", value: "private-name"),
            try SettingMapEntry(key: "futureField", value: "private-future-value")
        ])

        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "certMetadata_SERIAL-A",
                value: SettingValue(stringMap: knownMetadata),
                sourceScopeProvenance: mismatchedProvenance
            )],
            sourceSchema: .version(1),
            targetScope: destination.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        // Adding an unknown field must not turn the same wrong-scope input into an inert success.
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "certMetadata_SERIAL-A",
                value: SettingValue(stringMap: metadataWithUnknownField),
                sourceScopeProvenance: mismatchedProvenance
            )],
            sourceSchema: .version(1),
            targetScope: destination.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        let unversionedWithProvenance = try M06LegacyScopeProvenance(
            scope: destination.teamScope.identity,
            certificateID: certificateID
        )
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "certMetadata_SERIAL-A",
                value: SettingValue(stringMap: metadataWithUnknownField),
                sourceScopeProvenance: unversionedWithProvenance
            )],
            sourceSchema: .unversionedUserDefaults,
            targetScope: destination.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        let unknownFieldsWithMismatchedSerial = try SettingStringMap(entries: [
            try SettingMapEntry(key: "serialNumber", value: "SERIAL-B"),
            try SettingMapEntry(key: "futureField", value: "private-future-value")
        ])
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "certMetadata_SERIAL-A",
                value: SettingValue(stringMap: unknownFieldsWithMismatchedSerial),
                sourceScopeProvenance: try M06LegacyScopeProvenance(
                    scope: destination.teamScope.identity,
                    certificateID: certificateID
                )
            )],
            sourceSchema: .version(1),
            targetScope: destination.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "certMetadata_",
                value: SettingValue(stringMap: knownMetadata),
                sourceScopeProvenance: try M06LegacyScopeProvenance(
                    scope: destination.teamScope.identity,
                    certificateID: certificateID
                )
            )],
            sourceSchema: .version(1),
            targetScope: destination.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        let matchingProvenanceWithUnknownField = try M06LegacyScopeProvenance(
            scope: destination.teamScope.identity,
            certificateID: certificateID
        )
        let unknownEntry = try M06LegacySettingEntry(
            key: "certMetadata_SERIAL-A",
            value: SettingValue(stringMap: metadataWithUnknownField),
            sourceScopeProvenance: matchingProvenanceWithUnknownField
        )
        let retained = try M06Settings.migrateOwnerState(
            [unknownEntry],
            sourceSchema: .version(1),
            targetScope: destination.certificateOwnerScope
        )
        XCTAssertTrue(retained.certificateMetadataHints.isEmpty)
        XCTAssertEqual(retained.unconsumedLegacyEntries, [unknownEntry])
    }

    func testCertificateOwnerScopesRejectMalformedTeamIdentifiers() throws {
        let installation = InstallationID(try M06Fixture.uuidForTest("00000000-0000-0000-0000-000000000001"))
        let account = AccountID(try M06Fixture.uuidForTest("00000000-0000-0000-0000-000000000002"))
        for rawTeamID in ["TEAM!INVALID", "TEAM\nINVALID", String(repeating: "T", count: 129)] {
            let scope = try Scope(
                installationID: installation,
                accountID: account,
                teamID: AppleTeamID(rawTeamID)
            )
            XCTAssertThrowsError(try M06CertificateOwnerScope(identity: scope)) {
                XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
            }
            XCTAssertThrowsError(try M06LegacyScopeProvenance(scope: scope)) {
                XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
            }
        }
    }

    func testOwnerMigrationPreservesNilEmptyAndAllRecognizedMetadataFields() throws {
        let fixture = try M06Fixture()
        let scopeProvenance = try M06LegacyScopeProvenance(scope: fixture.teamScope.identity)
        let certificateID = try fixture.certificateID(byte: 7)
        let certificateProvenance = try M06LegacyScopeProvenance(
            scope: fixture.teamScope.identity,
            certificateID: certificateID
        )

        let absent = try M06Settings.migrateOwnerState(
            [], sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )
        XCTAssertNil(absent.serialIndexHint)
        XCTAssertTrue(absent.certificateMetadataHints.isEmpty)

        let explicitEmpty = try M06Settings.migrateOwnerState(
            [
                try M06LegacySettingEntry(key: "importedCertificateSerials", value: SettingValue(stringList: []), sourceScopeProvenance: scopeProvenance),
                try M06LegacySettingEntry(key: "certMetadata_EMPTY", value: SettingValue(stringMap: try SettingStringMap(entries: [])), sourceScopeProvenance: certificateProvenance)
            ],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )
        XCTAssertEqual(explicitEmpty.serialIndexHint?.serialNumbers, [])
        XCTAssertEqual(explicitEmpty.certificateMetadataHints.first?.metadata.entries, [])

        let metadata = try SettingStringMap(entries: [
            try SettingMapEntry(key: "name", value: "display"),
            try SettingMapEntry(key: "serialNumber", value: "SERIAL-A"),
            try SettingMapEntry(key: "machineIdentifier", value: "machine-id"),
            try SettingMapEntry(key: "machineName", value: "machine-name"),
            try SettingMapEntry(key: "requesterEmail", value: "requester@example.invalid")
        ])
        let full = try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "certMetadata_SERIAL-A", value: SettingValue(stringMap: metadata), sourceScopeProvenance: certificateProvenance)],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )
        XCTAssertEqual(full.certificateMetadataHints.first?.metadata, metadata)
        XCTAssertEqual(full.certificateMetadataHints.first?.serialNumber, "SERIAL-A")
        XCTAssertTrue(full.unconsumedLegacyEntries.isEmpty)
    }

    func testOwnerMigrationHonorsTypedListAndMetadataValueLimits() throws {
        let fixture = try M06Fixture()
        let scopeProvenance = try M06LegacyScopeProvenance(scope: fixture.teamScope.identity)
        let certificateID = try fixture.certificateID(byte: 8)
        let certificateProvenance = try M06LegacyScopeProvenance(
            scope: fixture.teamScope.identity,
            certificateID: certificateID
        )
        let maximumList = (0..<SettingValue.maximumListCount).map { "SERIAL-\($0)" }
        let serials = try SettingValue(stringList: maximumList)
        let migrated = try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "importedCertificateSerials", value: serials, sourceScopeProvenance: scopeProvenance)],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )
        XCTAssertEqual(migrated.serialIndexHint?.serialNumbers.count, SettingValue.maximumListCount)

        XCTAssertThrowsError(try SettingValue(stringList: (0...SettingValue.maximumListCount).map { "SERIAL-\($0)" })) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }
        XCTAssertThrowsError(try SettingValue(stringList: [String(repeating: "S", count: SettingValue.maximumStringBytes + 1)])) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }

        let maximumMetadataValue = String(repeating: "M", count: SettingMapEntry.maximumValueBytes)
        let metadata = try SettingStringMap(entries: [try SettingMapEntry(key: "name", value: maximumMetadataValue)])
        let metadataResult = try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "certMetadata_SERIAL", value: SettingValue(stringMap: metadata), sourceScopeProvenance: certificateProvenance)],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )
        XCTAssertEqual(metadataResult.certificateMetadataHints.first?.metadata, metadata)
        XCTAssertThrowsError(try SettingMapEntry(key: "name", value: String(repeating: "M", count: SettingMapEntry.maximumValueBytes + 1))) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }
    }

    func testOwnerStateMigrationEnforcesRecognizedEntryCountBoundary() throws {
        let fixture = try M06Fixture()
        let emptyMetadata = SettingValue(stringMap: try SettingStringMap(entries: []))
        let maximumEntries = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M06LegacySettingEntry(key: "certMetadata_SERIAL-\(index)", value: emptyMetadata)
        }

        let accepted = try M06Settings.migrateOwnerState(
            maximumEntries,
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )
        XCTAssertEqual(accepted.unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)
        XCTAssertTrue(accepted.certificateMetadataHints.isEmpty)

        let oneOver = try M06LegacySettingEntry(
            key: "certMetadata_SERIAL-\(ConfigSnapshot.maximumCompatibilityEntries)",
            value: emptyMetadata
        )
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            maximumEntries + [oneOver],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }
    }

    func testOwnerMigrationIsDeterministicAndRetainsSerialListOrderAndEmptySemantics() throws {
        let fixture = try M06Fixture()
        let accountTeamProvenance = try M06LegacyScopeProvenance(scope: fixture.teamScope.identity)
        let certID = try fixture.certificateID(byte: 3)
        let metadataProvenance = try M06LegacyScopeProvenance(scope: fixture.teamScope.identity, certificateID: certID)
        let metadata = try SettingStringMap(entries: [try SettingMapEntry(key: "name", value: "label")])
        let entries = [
            try M06LegacySettingEntry(key: "importedCertificateSerials", value: SettingValue(stringList: ["B", "A"]), sourceScopeProvenance: accountTeamProvenance),
            try M06LegacySettingEntry(key: "certMetadata_A", value: SettingValue(stringMap: metadata), sourceScopeProvenance: metadataProvenance),
            try M06LegacySettingEntry(key: "opaque", value: try SettingValue(string: "v"))
        ]
        let expected = try M06Settings.migrateOwnerState(entries, sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope)
        XCTAssertEqual(expected, try M06Settings.migrateOwnerState(Array(entries.reversed()), sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope))
        XCTAssertEqual(expected, try M06Settings.migrateOwnerState([entries[1], entries[2], entries[0]], sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope))
        XCTAssertEqual(expected.serialIndexHint?.serialNumbers, ["B", "A"], "The historical array order is preserved.")

        let explicitEmpty = try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(key: "importedCertificateSerials", value: try SettingValue(stringList: []), sourceScopeProvenance: accountTeamProvenance)],
            sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope
        )
        XCTAssertEqual(explicitEmpty.serialIndexHint?.serialNumbers, [])
        XCTAssertNil(try M06Settings.migrateOwnerState([], sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope).serialIndexHint)
    }

    func testSET108DescriptorAndMigrationUseAccountTeamIndexWithoutCertificateIdentity() throws {
        let fixture = try M06Fixture()
        let descriptor = try XCTUnwrap(M06Settings.ownerStateDescriptors().first)
        XCTAssertEqual(descriptor.id.rawValue, "SET-108")
        XCTAssertEqual(descriptor.scope, .accountTeam)

        let provenance = try M06LegacyScopeProvenance(scope: fixture.teamScope.identity)
        XCTAssertNil(provenance.certificateID)
        let migration = try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "importedCertificateSerials",
                value: SettingValue(stringList: ["SERIAL-B", "SERIAL-A"]),
                sourceScopeProvenance: provenance
            )],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )
        XCTAssertEqual(migration.serialIndexHint?.scope.identity, fixture.teamScope.identity)
        XCTAssertEqual(migration.serialIndexHint?.serialNumbers, ["SERIAL-B", "SERIAL-A"])
        XCTAssertNil(migration.serialIndexHint?.scope.identity.sourceID)

        let certificateBound = try M06LegacyScopeProvenance(
            scope: fixture.teamScope.identity,
            certificateID: try fixture.certificateID(byte: 15)
        )
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(
            [try M06LegacySettingEntry(
                key: "importedCertificateSerials",
                value: SettingValue(stringList: ["SERIAL-A"]),
                sourceScopeProvenance: certificateBound
            )],
            sourceSchema: .version(1),
            targetScope: fixture.certificateOwnerScope
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testOwnerProjectionBindsCertificateDigestAndNeverClaimsSigningAuthority() throws {
        let fixture = try M06Fixture()
        let recordA = try M06ImportedCertificateRecord(
            scope: fixture.certificateOwnerScope,
            certificateID: fixture.certificateID(byte: 4),
            displayName: "first-private-label",
            serialNumber: "SERIAL-SHARED",
            importedAt: Date(timeIntervalSince1970: 100),
            origin: .imported,
            formatVersion: 1
        )
        let recordB = try M06ImportedCertificateRecord(
            scope: fixture.certificateOwnerScope,
            certificateID: fixture.certificateID(byte: 5),
            displayName: nil,
            serialNumber: "SERIAL-SHARED",
            importedAt: Date(timeIntervalSince1970: 200),
            origin: .imported,
            formatVersion: 1
        )
        let projection = try M06ImportedCertificateProjection(
            scope: fixture.certificateOwnerScope,
            revision: try IdentityRevision(rawValue: 8),
            records: [recordB, recordA]
        )
        XCTAssertEqual(projection.records.map(\.certificateID), [recordA.certificateID, recordB.certificateID].sorted { $0.digest.hex < $1.digest.hex })
        XCTAssertEqual(projection.revision.rawValue, 8)
        XCTAssertTrue(projection.requiresCurrentIdentityInspection)
        XCTAssertFalse(String(describing: projection).contains("first-private-label"))
        XCTAssertFalse(String(reflecting: projection).contains("SERIAL-SHARED"))

        let wrongScope = try M06Fixture(otherTeam: true)
        XCTAssertThrowsError(try M06ImportedCertificateProjection(
            scope: fixture.certificateOwnerScope,
            revision: try IdentityRevision(rawValue: 9),
            records: [try M06ImportedCertificateRecord(
                scope: wrongScope.certificateOwnerScope,
                certificateID: fixture.certificateID(byte: 6),
                displayName: nil,
                serialNumber: nil,
                importedAt: Date(timeIntervalSince1970: 300),
                origin: .imported,
                formatVersion: 1
            )]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        XCTAssertThrowsError(try M06ImportedCertificateProjection(
            scope: fixture.certificateOwnerScope,
            revision: try IdentityRevision(rawValue: 10),
            records: [recordA, recordA]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testOwnerProjectionAcceptsMaximumRecordCountAndRejectsOneOver() throws {
        let fixture = try M06Fixture()
        let records = try (0..<M06ImportedCertificateProjection.maximumRecords).map { index in
            try M06ImportedCertificateRecord(
                scope: fixture.certificateOwnerScope,
                certificateID: fixture.certificateID(byte: UInt8(index)),
                displayName: nil,
                serialNumber: nil,
                importedAt: Date(timeIntervalSince1970: TimeInterval(index)),
                origin: .imported,
                formatVersion: 1
            )
        }
        let maximum = try M06ImportedCertificateProjection(
            scope: fixture.certificateOwnerScope,
            revision: try IdentityRevision(rawValue: 11),
            records: records
        )
        XCTAssertEqual(maximum.records.count, M06ImportedCertificateProjection.maximumRecords)

        XCTAssertThrowsError(try M06ImportedCertificateProjection(
            scope: fixture.certificateOwnerScope,
            revision: try IdentityRevision(rawValue: 12),
            records: records + [records[0]]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testLegacyFailuresAndSuccessfulProjectionsRedactPrivateMetadata() throws {
        let fixture = try M06Fixture()
        let sentinels = ["ACCOUNT-PRIVATE-SENTINEL", "TEAM-PRIVATE-SENTINEL", "REQUESTER-PRIVATE-SENTINEL"]
        let entry = try M06LegacySettingEntry(key: "private-key-\(sentinels[0])", value: try SettingValue(string: sentinels[2]))
        XCTAssertFalse(String(describing: entry).contains(sentinels[0]))
        XCTAssertFalse(String(reflecting: entry).contains(sentinels[2]))

        do {
            _ = try M06Settings.migrateConfiguration(
                [try M06LegacySettingEntry(key: "SET-061", value: try SettingValue(string: sentinels[2]))],
                sourceSchema: .version(1), accountScope: fixture.accountScope
            )
            XCTFail("Expected a typed invalid-input error")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .invalidInput)
            let text = String(describing: failure) + String(reflecting: failure)
            for sentinel in sentinels { XCTAssertFalse(text.contains(sentinel)) }
        }

        let projection = try M06AccountConfiguration(
            snapshot: try fixture.snapshot(revision: 1, settings: []),
            expectedScope: fixture.accountScope,
            expectedRevision: ConfigurationRevision(rawValue: 1)
        )
        XCTAssertTrue(projection.keepSigningCertificatesAfterLogout)
        XCTAssertFalse(String(describing: projection).contains(sentinels[0]))
        XCTAssertFalse(String(reflecting: projection).contains(sentinels[1]))

        let installation = InstallationID(try M06Fixture.uuidForTest("f00df00d-0000-0000-0000-000000000001"))
        let account = AccountID(try M06Fixture.uuidForTest("f00df00d-0000-0000-0000-000000000002"))
        let privateTeam = AppleTeamID("TEAMPRIVATE77")
        let otherTeam = AppleTeamID("TEAMPRIVATE78")
        let privateScope = try Scope(installationID: installation, accountID: account, teamID: privateTeam)
        let otherScope = try Scope(installationID: installation, accountID: account, teamID: otherTeam)
        let privateOwnerScope = try M06CertificateOwnerScope(identity: privateScope)
        let certID = try fixture.certificateID(byte: 9)
        let privateMetadata = try SettingStringMap(entries: [
            try SettingMapEntry(key: "name", value: "CERTIFICATE-PRIVATE-SENTINEL"),
            try SettingMapEntry(key: "requesterEmail", value: "REQUESTER-PRIVATE-SENTINEL")
        ])
        let privateEntry = try M06LegacySettingEntry(
            key: "certMetadata_PRIVATE-KEY-SENTINEL",
            value: SettingValue(stringMap: privateMetadata),
            sourceScopeProvenance: try M06LegacyScopeProvenance(scope: privateScope, certificateID: certID)
        )
        let successfulMigration = try M06Settings.migrateOwnerState(
            [privateEntry],
            sourceSchema: .version(1),
            targetScope: privateOwnerScope
        )
        let successfulText = String(describing: successfulMigration) + String(reflecting: successfulMigration)
        XCTAssertFalse(successfulText.contains("CERTIFICATE-PRIVATE-SENTINEL"))
        XCTAssertFalse(successfulText.contains("REQUESTER-PRIVATE-SENTINEL"))
        XCTAssertFalse(successfulText.contains("TEAMPRIVATE77"))
        XCTAssertFalse(successfulText.contains("f00df00d"))

        do {
            _ = try M06Settings.migrateOwnerState(
                [try M06LegacySettingEntry(
                    key: "certMetadata_PRIVATE-KEY-SENTINEL",
                    value: SettingValue(stringMap: privateMetadata),
                    sourceScopeProvenance: try M06LegacyScopeProvenance(scope: otherScope, certificateID: certID)
                )],
                sourceSchema: .version(1),
                targetScope: privateOwnerScope
            )
            XCTFail("Mismatched owner scope must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .staleGeneration)
            let failureText = String(describing: failure) + String(reflecting: failure)
            for sentinel in ["CERTIFICATE-PRIVATE-SENTINEL", "REQUESTER-PRIVATE-SENTINEL", "TEAMPRIVATE77", "f00df00d", "PRIVATE-KEY-SENTINEL"] {
                XCTAssertFalse(failureText.contains(sentinel))
            }
        }
    }

    func testCompatibilityRetentionUsesOverflowSafeSharedByteBudget() throws {
        let fixture = try M06Fixture()
        let exactEntries = try M06Fixture.opaqueEntries(totalBytes: ConfigSnapshot.maximumCompatibilityBytes)
        let exact = try M06Settings.migrateConfiguration(exactEntries, sourceSchema: .version(1), accountScope: fixture.accountScope)
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, exactEntries.count)

        let overEntries = try M06Fixture.opaqueEntries(totalBytes: ConfigSnapshot.maximumCompatibilityBytes + 1)
        XCTAssertThrowsError(try M06Settings.migrateConfiguration(overEntries, sourceSchema: .version(1), accountScope: fixture.accountScope)) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }

        let ownerExact = try M06Settings.migrateOwnerState(exactEntries, sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope)
        XCTAssertEqual(ownerExact.unconsumedLegacyEntries.count, exactEntries.count)
        XCTAssertThrowsError(try M06Settings.migrateOwnerState(overEntries, sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope)) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }

        let largeMap = try SettingStringMap(entries: (0..<20).map { index in
            try SettingMapEntry(key: "k\(index)", value: String(repeating: "x", count: 4_096))
        })
        let opaqueTyped = try M06LegacySettingEntry(key: "future-map", value: SettingValue(stringMap: largeMap))
        XCTAssertThrowsError(try M06Settings.migrateOwnerState([opaqueTyped], sourceSchema: .version(1), targetScope: fixture.certificateOwnerScope)) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }
    }

    func testCancellationBeforeAndAfterConfigurationReadDoesNotPublishProjection() async throws {
        let fixture = try M06Fixture()
        let snapshot = try fixture.snapshot(revision: 1, settings: [])

        let startGate = M06StartGate()
        let beforeReadPort = M06GatedConfigurationPort(snapshot: snapshot)
        let beforeTask = Task {
            await startGate.wait()
            return try await M06Settings.loadAccountConfiguration(
                from: beforeReadPort,
                expectedScope: fixture.accountScope,
                expectedRevision: ConfigurationRevision(rawValue: 1)
            )
        }
        beforeTask.cancel()
        await startGate.release()
        do {
            _ = try await beforeTask.value
            XCTFail("Cancelled read must not deliver a projection")
        } catch is CancellationError {
            let snapshotCalls = await beforeReadPort.snapshotCallCount
            XCTAssertEqual(snapshotCalls, 0)
        }

        let afterReadPort = M06GatedConfigurationPort(snapshot: snapshot)
        let afterTask = Task {
            try await M06Settings.loadAccountConfiguration(
                from: afterReadPort,
                expectedScope: fixture.accountScope,
                expectedRevision: ConfigurationRevision(rawValue: 1)
            )
        }
        await afterReadPort.waitForSnapshotRead()
        afterTask.cancel()
        await afterReadPort.releaseSnapshot()
        do {
            _ = try await afterTask.value
            XCTFail("Cancellation after the M02 read must not publish a projection")
        } catch is CancellationError {
            let snapshotCalls = await afterReadPort.snapshotCallCount
            let mutationCalls = await afterReadPort.mutationCallCount
            XCTAssertEqual(snapshotCalls, 1)
            XCTAssertEqual(mutationCalls, 0)
        }

        let successPort = M06GatedConfigurationPort(snapshot: snapshot, blocksRead: false)
        let delivered = try await M06Settings.loadAccountConfiguration(
            from: successPort,
            expectedScope: fixture.accountScope,
            expectedRevision: ConfigurationRevision(rawValue: 1)
        )
        XCTAssertTrue(delivered.keepSigningCertificatesAfterLogout)
        let mutationCalls = await successPort.mutationCallCount
        XCTAssertEqual(mutationCalls, 0)
    }
}

private struct M06Fixture {
    let accountScope: SettingScope
    let teamScope: SettingScope
    let certificateOwnerScope: M06CertificateOwnerScope

    init(otherAccount: Bool = false, otherTeam: Bool = false, otherInstallation: Bool = false) throws {
        let installation = InstallationID(try Self.uuidForTest(otherInstallation
            ? "00000000-0000-0000-0000-000000000003"
            : "00000000-0000-0000-0000-000000000001"))
        let account = AccountID(try Self.uuidForTest(otherAccount
            ? "00000000-0000-0000-0000-000000000012"
            : "00000000-0000-0000-0000-000000000002"))
        let team = AppleTeamID(otherTeam ? "TEAMTWO" : "TEAMONE")
        accountScope = try SettingScope(installationID: installation, accountID: account)
        teamScope = try SettingScope(installationID: installation, accountID: account, teamID: team)
        certificateOwnerScope = try M06CertificateOwnerScope(identity: teamScope.identity)
    }

    static func uuidForTest(_ value: String) throws -> UUID {
        guard let uuid = UUID(uuidString: value) else {
            throw Failure(classification: M06TestFailure.classification)
        }
        return uuid
    }

    func retentionSetting(value: Bool) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-061"), scope: accountScope),
            value: SettingValue(boolean: value),
            businessOwner: .signingIdentities
        )
    }

    func snapshot(
        revision: UInt64,
        schemaVersion: UInt32 = SettingSchema.v1Version,
        settings: [ConfigurationSetting]
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: accountScope.identity,
                schemaVersion: schemaVersion,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: accountScope,
            settings: settings
        )
    }

    func certificateID(byte: UInt8) throws -> CertificateID {
        let digest = try SHA256Digest(bytes: Data(repeating: byte, count: 32))
        return CertificateID(digest: digest)
    }

    static func opaqueEntries(totalBytes: Int) throws -> [M06LegacySettingEntry] {
        guard totalBytes >= 0 else { throw Failure(classification: M06TestFailure.classification) }
        let keys = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var entries: [M06LegacySettingEntry] = []
        var remaining = totalBytes
        var index = 0
        while remaining > 0 {
            guard index < keys.count else { throw Failure(classification: M06TestFailure.classification) }
            let key = String(keys[index])
            let costForKey = key.utf8.count
            guard remaining >= costForKey else { throw Failure(classification: M06TestFailure.classification) }
            let valueBytes = min(SettingValue.maximumStringBytes, remaining - costForKey)
            entries.append(try M06LegacySettingEntry(
                key: key,
                value: SettingValue(string: String(repeating: "x", count: valueBytes))
            ))
            remaining -= costForKey + valueBytes
            index += 1
        }
        return entries
    }
}

private actor M06StartGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in self.continuation = continuation }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor M06GatedConfigurationPort: ConfigurationPort {
    private let snapshotValue: ConfigSnapshot
    private var readContinuation: CheckedContinuation<Void, Never>?
    private var wasReleased = false
    private var readContinuationForTest: CheckedContinuation<Void, Never>?
    private var readStarted = false
    private var storedSnapshotCalls = 0
    private var storedMutationCalls = 0

    init(snapshot: ConfigSnapshot, blocksRead: Bool = true) {
        snapshotValue = snapshot
        wasReleased = !blocksRead
    }

    var snapshotCallCount: Int { storedSnapshotCalls }
    var mutationCallCount: Int { storedMutationCalls }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        storedSnapshotCalls += 1
        readStarted = true
        readContinuationForTest?.resume()
        readContinuationForTest = nil
        if !wasReleased {
            await withCheckedContinuation { continuation in readContinuation = continuation }
        }
        return snapshotValue
    }

    func waitForSnapshotRead() async {
        if readStarted { return }
        await withCheckedContinuation { continuation in readContinuationForTest = continuation }
    }

    func releaseSnapshot() {
        wasReleased = true
        readContinuation?.resume()
        readContinuation = nil
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        storedMutationCalls += 1
        throw Failure(classification: M06TestFailure.classification)
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        storedMutationCalls += 1
        throw Failure(classification: M06TestFailure.classification)
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        storedMutationCalls += 1
        throw Failure(classification: M06TestFailure.classification)
    }
}

private enum M06TestFailure {
    static let classification = FailureClassification(
        domain: .configuration,
        code: .invalidInput,
        phase: .validating,
        retry: .never,
        effectCertainty: .unavailable,
        recoveryAction: .repairConfiguration
    )
}
