import XCTest
@testable import ByStoreDomain

final class BSTCFG0019Tests: XCTestCase {
    func testSET072DescriptorPreservesM15OwnershipAndInternalSemantics() throws {
        let descriptor = try M15Settings.ownerSettingDescriptor()

        XCTAssertEqual(descriptor.id.rawValue, M15Settings.set072)
        XCTAssertEqual(descriptor.legacyKey, "presentedLaunchReminderNotification")
        XCTAssertEqual(descriptor.valueKind, .boolean)
        XCTAssertEqual(descriptor.sourceDefault, SettingValue(boolean: false))
        XCTAssertFalse(descriptor.acceptedDefault)
        XCTAssertEqual(descriptor.allowedValues, [SettingValue(boolean: false), SettingValue(boolean: true)])
        XCTAssertEqual(descriptor.businessOwner, .notifications)
        XCTAssertEqual(descriptor.writer, .notifications)
        XCTAssertEqual(descriptor.scope, .installationGlobal)
        XCTAssertEqual(descriptor.storage, .ownerDatabase)
        XCTAssertEqual(descriptor.privacy, .privateMetadata)
        XCTAssertEqual(descriptor.migration, .ownerV1RevalidateOrReconstruct)
        XCTAssertEqual(descriptor.readConsumer, .notifications)
        XCTAssertEqual(descriptor.effect, .internalState)
        XCTAssertEqual(descriptor.restartPolicy, .none)

        // The M15 contract uses its own descriptor type and offers no CFG-v1 descriptor or writer.
        XCTAssertEqual(String(describing: type(of: descriptor)), "M15OwnerSettingDescriptor")
    }

    func testAbsentStateUsesFalseWhileExplicitFalseRemainsIdentifiable() throws {
        let scope = try Self.installationScope(1)
        let schema = try Self.storeSchema(2)
        let revision = try Self.storeRevision(schema: schema, scope: scope, value: 3)

        let absent = try M15Settings.project(
            state: nil, expectedScope: scope, schema: schema, storeRevision: revision
        )
        XCTAssertFalse(absent.presentedLaunchReminderNotification)
        XCTAssertFalse(absent.hasExplicitlyStoredValue)
        XCTAssertNil(absent.ownerRevision)

        let explicitFalse = try Self.state(scope: scope, ownerRevision: 1, value: false)
        let falseProjection = try M15Settings.project(
            state: explicitFalse, expectedScope: scope, schema: schema, storeRevision: revision
        )
        XCTAssertFalse(falseProjection.presentedLaunchReminderNotification)
        XCTAssertTrue(falseProjection.hasExplicitlyStoredValue)
        XCTAssertEqual(falseProjection.ownerRevision?.rawValue, 1)

        let explicitTrue = try Self.state(scope: scope, ownerRevision: 2, value: true)
        let trueProjection = try M15Settings.project(
            state: explicitTrue, expectedScope: scope, schema: schema, storeRevision: revision
        )
        XCTAssertTrue(trueProjection.presentedLaunchReminderNotification)
        XCTAssertTrue(trueProjection.hasExplicitlyStoredValue)
        XCTAssertEqual(trueProjection.ownerRevision?.rawValue, 2)
    }

    func testStateRequiresInstallationGlobalScopeAndOwnerSchemaV1() throws {
        let installation = Self.installationID(3)
        let accountScope = try Scope(installationID: installation, accountID: Self.accountID(7))
        let revision = try M15OwnerStateRevision(rawValue: 1)

        XCTAssertThrowsError(try M15LaunchReminderState(
            scope: accountScope,
            ownerRevision: revision,
            presentedLaunchReminderNotification: true
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M15LaunchReminderState(
            scope: try Self.installationScope(3),
            schemaVersion: 2,
            ownerRevision: revision,
            presentedLaunchReminderNotification: true
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M15OwnerStateRevision(rawValue: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try M15OwnerStateRevision(rawValue: .max).successor(scope: try Self.installationScope(3))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testProjectionRejectsForeignScopeStaleOwnerRevisionAndStoreSchema() throws {
        let scope = try Self.installationScope(4)
        let otherScope = try Self.installationScope(5)
        let schema = try Self.storeSchema(6)
        let revision = try Self.storeRevision(schema: schema, scope: scope, value: 2)
        let state = try Self.state(scope: otherScope, ownerRevision: 1, value: true)

        XCTAssertThrowsError(try M15Settings.project(
            state: state, expectedScope: scope, schema: schema, storeRevision: revision
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let tooNew = try Self.state(scope: scope, ownerRevision: 3, value: true)
        XCTAssertThrowsError(try M15Settings.project(
            state: tooNew, expectedScope: scope, schema: schema, storeRevision: revision
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let wrongStoreRevision = try Self.storeRevision(schema: schema, scope: otherScope, value: 2)
        XCTAssertThrowsError(try M15Settings.project(
            state: nil, expectedScope: scope, schema: schema, storeRevision: wrongStoreRevision
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let incompatibleSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(7)), version: 1, minimumReadableVersion: 1
        )
        XCTAssertThrowsError(try M15Settings.project(
            state: nil, expectedScope: scope, schema: incompatibleSchema, storeRevision: revision
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let accountScope = try Scope(installationID: Self.installationID(4), accountID: Self.accountID(8))
        let accountRevision = try Self.storeRevision(schema: schema, scope: accountScope, value: 2)
        XCTAssertThrowsError(try M15Settings.project(
            state: nil, expectedScope: accountScope, schema: schema, storeRevision: accountRevision
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let equalRevisionState = try Self.state(scope: scope, ownerRevision: 2, value: false)
        let equalRevisionProjection = try M15Settings.project(
            state: equalRevisionState, expectedScope: scope, schema: schema, storeRevision: revision
        )
        XCTAssertEqual(equalRevisionProjection.ownerRevision?.rawValue, revision.value)
        XCTAssertFalse(equalRevisionProjection.presentedLaunchReminderNotification)
        XCTAssertTrue(equalRevisionProjection.hasExplicitlyStoredValue)

        let maximumOwnerRevision = try Self.state(scope: scope, ownerRevision: .max, value: true)
        let maximumStoreRevision = try Self.storeRevision(schema: schema, scope: scope, value: .max)
        XCTAssertTrue(try M15Settings.project(
            state: maximumOwnerRevision,
            expectedScope: scope,
            schema: schema,
            storeRevision: maximumStoreRevision
        ).presentedLaunchReminderNotification)
    }

    func testOwnerV1MigrationPreservesAbsentExplicitFalseAndTrue() throws {
        let scope = try Self.installationScope(9)

        let absent = try M15Settings.migrateOwnerV1([], sourceSchema: .ownerV1(1), destinationScope: scope)
        XCTAssertNil(absent.presentedLaunchReminderNotification)
        XCTAssertNil(try absent.persistedState(ownerRevision: M15OwnerStateRevision(rawValue: 1)))

        let explicitFalseEntry = try Self.entry(
            M15Settings.legacyKey, SettingValue(boolean: false), scope: scope
        )
        let explicitFalse = try M15Settings.migrateOwnerV1(
            [explicitFalseEntry], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(explicitFalse.presentedLaunchReminderNotification, false)
        XCTAssertEqual(
            try explicitFalse.persistedState(ownerRevision: M15OwnerStateRevision(rawValue: 1))?
                .presentedLaunchReminderNotification,
            false
        )

        let explicitTrueEntry = try Self.entry(
            M15Settings.legacyKey, SettingValue(boolean: true), scope: scope
        )
        let explicitTrue = try M15Settings.migrateOwnerV1(
            [explicitTrueEntry], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(explicitTrue.presentedLaunchReminderNotification, true)
        XCTAssertEqual(
            try explicitTrue.persistedState(ownerRevision: M15OwnerStateRevision(rawValue: 2))?
                .presentedLaunchReminderNotification,
            true
        )
    }

    func testOwnerV1MigrationRejectsInvalidVersionTypeScopeAndProvenance() throws {
        let scope = try Self.installationScope(10)
        let foreignScope = try Self.installationScope(11)
        let typedEntry = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: scope)
        let wrongType = try Self.entry(
            M15Settings.legacyKey, SettingValue(integer: 1), scope: scope
        )
        let foreignProvenance = try Self.entry(
            M15Settings.legacyKey, SettingValue(boolean: true), scope: foreignScope
        )
        let missingProvenance = try Self.entry("opaque", SettingValue(boolean: false), scope: nil)
        let accountScope = try Scope(installationID: Self.installationID(10), accountID: Self.accountID(12))

        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [], sourceSchema: .ownerV1(2), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [wrongType], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [foreignProvenance], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [missingProvenance], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [typedEntry], sourceSchema: .ownerV1(1), destinationScope: accountScope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testOwnerV1RequiresExactInstallationProvenanceForEveryEntry() throws {
        let scope = try Self.installationScope(0x15)
        let otherInstallation = try Self.installationScope(0x16)
        let narrowerScope = try Scope(
            installationID: Self.installationID(0x15),
            accountID: Self.accountID(0x17)
        )
        let recognized = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: scope)
        let recognizedWithoutProvenance = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: nil)
        let recognizedForeign = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: otherInstallation)
        let recognizedNarrower = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: narrowerScope)
        let unknown = try Self.entry("opaque-owner-field", SettingValue(string: "private"), scope: scope)
        let unknownWithoutProvenance = try Self.entry("opaque-owner-field", SettingValue(string: "private"), scope: nil)
        let unknownForeign = try Self.entry("opaque-owner-field", SettingValue(string: "private"), scope: otherInstallation)
        let unknownNarrower = try Self.entry("opaque-owner-field", SettingValue(string: "private"), scope: narrowerScope)

        XCTAssertEqual(
            try M15Settings.migrateOwnerV1([recognized], sourceSchema: .ownerV1(1), destinationScope: scope)
                .presentedLaunchReminderNotification,
            true
        )
        XCTAssertEqual(
            try M15Settings.migrateOwnerV1([unknown], sourceSchema: .ownerV1(1), destinationScope: scope)
                .unconsumedLegacyEntries,
            [unknown]
        )

        for invalidEntry in [recognizedWithoutProvenance, recognizedForeign, recognizedNarrower,
                             unknownWithoutProvenance, unknownForeign, unknownNarrower] {
            XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
                [invalidEntry], sourceSchema: .ownerV1(1), destinationScope: scope
            )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        }

        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [recognized, unknownWithoutProvenance], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [try Self.entry(M15Settings.legacyKey, SettingValue(integer: 1), scope: scope), unknown],
            sourceSchema: .ownerV1(1),
            destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let mixedUnknown = [unknown, unknownForeign]
        for permutation in [mixedUnknown, Array(mixedUnknown.reversed())] {
            XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
                permutation, sourceSchema: .ownerV1(1), destinationScope: scope
            )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        }

        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [unknown], sourceSchema: .ownerV1(2), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testOwnerV1MigrationPreservesUnknownEntriesAndIsPermutationDeterministic() throws {
        let scope = try Self.installationScope(13)
        let entries = [
            try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: scope),
            try Self.entry("opaque-private-z", SettingValue(string: "PRIVATE_VALUE_Z"), scope: scope),
            try Self.entry("opaque-private-a", SettingValue(integer: 42), scope: scope)
        ]

        let original = try M15Settings.migrateOwnerV1(entries, sourceSchema: .ownerV1(1), destinationScope: scope)
        let reversed = try M15Settings.migrateOwnerV1(
            Array(entries.reversed()), sourceSchema: .ownerV1(1), destinationScope: scope
        )
        let shuffled = try M15Settings.migrateOwnerV1(
            [entries[1], entries[0], entries[2]], sourceSchema: .ownerV1(1), destinationScope: scope
        )

        XCTAssertEqual(original, reversed)
        XCTAssertEqual(original, shuffled)
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.key), ["opaque-private-a", "opaque-private-z"])
        XCTAssertEqual(original.unconsumedLegacyEntries.first?.value, SettingValue(integer: 42))
        XCTAssertEqual(original.unconsumedLegacyEntries.last?.value, try SettingValue(string: "PRIVATE_VALUE_Z"))
        XCTAssertTrue(original.unconsumedLegacyEntries.allSatisfy { $0.sourceScopeProvenance == scope })
        XCTAssertEqual(original.presentedLaunchReminderNotification, true)
    }

    func testUnknownCompatibilityPreservesEveryBoundedSettingValueKind() throws {
        let scope = try Self.installationScope(0x31)
        let map = try SettingStringMap(entries: [try SettingMapEntry(key: "private", value: "opaque")])
        let values: [(String, SettingValue)] = [
            ("unknown-bool", SettingValue(boolean: true)),
            ("unknown-int", SettingValue(integer: 42)),
            ("unknown-decimal", try SettingValue(decimal: 4.25)),
            ("unknown-string", try SettingValue(string: "münchen")),
            ("unknown-date", try SettingValue(date: Date(timeIntervalSinceReferenceDate: 12))),
            ("unknown-list", try SettingValue(stringList: ["", "é", "plain"])),
            ("unknown-map", SettingValue(stringMap: map))
        ]
        let entries = try values.map { key, value in try Self.entry(key, value, scope: scope) }

        let migrated = try M15Settings.migrateOwnerV1(
            entries, sourceSchema: .ownerV1(1), destinationScope: scope
        )

        XCTAssertNil(migrated.presentedLaunchReminderNotification)
        XCTAssertEqual(migrated.unconsumedLegacyEntries.map(\.key), values.map(\.0).sorted())
        for (key, value) in values {
            XCTAssertEqual(migrated.unconsumedLegacyEntries.first { $0.key == key }?.value, value)
        }
        XCTAssertTrue(migrated.unconsumedLegacyEntries.allSatisfy { $0.sourceScopeProvenance == scope })
    }

    func testOwnerV1RejectsExactDuplicateKeysUsingInvalidInputClassification() throws {
        let scope = try Self.installationScope(14)
        let recognizedFalse = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: false), scope: scope)
        let recognizedTrue = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: scope)
        let recognizedIdentical = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: false), scope: scope)
        let unknown = try Self.entry("opaque", SettingValue(string: "x"), scope: scope)

        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [recognizedFalse, recognizedTrue], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [recognizedFalse, recognizedIdentical], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [unknown, unknown], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testOwnerV1RecognizesExactAliasAndPreservesCaseDistinctUnknownKeys() throws {
        let scope = try Self.installationScope(0x18)
        let upperAlias = try Self.entry(M15Settings.legacyKey.uppercased(), SettingValue(boolean: false), scope: scope)
        let lowerAlias = try Self.entry(M15Settings.legacyKey.lowercased(), SettingValue(boolean: true), scope: scope)
        let mixedAlias = try Self.entry("presentedLaunchRemindeRNotification", SettingValue(integer: 7), scope: scope)
        let recognized = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: true), scope: scope)
        let canonicalID = try Self.entry(M15Settings.set072, SettingValue(string: "opaque"), scope: scope)

        let exactRecognition = try M15Settings.migrateOwnerV1(
            [recognized], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(exactRecognition.presentedLaunchReminderNotification, true)

        let exactPlusVariants = try M15Settings.migrateOwnerV1(
            [recognized, upperAlias, lowerAlias, mixedAlias, canonicalID],
            sourceSchema: .ownerV1(1),
            destinationScope: scope
        )
        XCTAssertEqual(exactPlusVariants.presentedLaunchReminderNotification, true)
        XCTAssertEqual(
            exactPlusVariants.unconsumedLegacyEntries.map(\.key),
            [M15Settings.set072, M15Settings.legacyKey.lowercased(), M15Settings.legacyKey.uppercased(),
             "presentedLaunchRemindeRNotification"].sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        )

        let greekLower = try Self.entry("σ-opaque", SettingValue(string: "one"), scope: scope)
        let greekUpper = try Self.entry("Σ-opaque", SettingValue(string: "two"), scope: scope)
        let asciiLower = try Self.entry("opaque-feature", SettingValue(string: "same"), scope: scope)
        let asciiUpper = try Self.entry("OPAQUE-FEATURE", SettingValue(string: "same"), scope: scope)
        let unicodeCasePair = try M15Settings.migrateOwnerV1(
            [greekLower, greekUpper, asciiLower, asciiUpper], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(unicodeCasePair.unconsumedLegacyEntries.count, 4)
        XCTAssertTrue(unicodeCasePair.unconsumedLegacyEntries.contains { Array($0.key.utf8) == Array("σ-opaque".utf8) })
        XCTAssertTrue(unicodeCasePair.unconsumedLegacyEntries.contains { Array($0.key.utf8) == Array("Σ-opaque".utf8) })
        XCTAssertTrue(unicodeCasePair.unconsumedLegacyEntries.contains { Array($0.key.utf8) == Array("opaque-feature".utf8) })
        XCTAssertTrue(unicodeCasePair.unconsumedLegacyEntries.contains { Array($0.key.utf8) == Array("OPAQUE-FEATURE".utf8) })

        let variantsOnly = try M15Settings.migrateOwnerV1(
            [upperAlias], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertNil(variantsOnly.presentedLaunchReminderNotification)
        XCTAssertEqual(Array(variantsOnly.unconsumedLegacyEntries[0].key.utf8), Array(upperAlias.key.utf8))

        let permutations = [
            [recognized, upperAlias, lowerAlias, canonicalID],
            [canonicalID, lowerAlias, upperAlias, recognized],
            [upperAlias, recognized, canonicalID, lowerAlias]
        ]
        let results = try permutations.map {
            try M15Settings.migrateOwnerV1($0, sourceSchema: .ownerV1(1), destinationScope: scope)
        }
        XCTAssertEqual(results[0].presentedLaunchReminderNotification, results[1].presentedLaunchReminderNotification)
        XCTAssertEqual(results[1].presentedLaunchReminderNotification, results[2].presentedLaunchReminderNotification)
        XCTAssertEqual(results[0].unconsumedLegacyEntries.map { Array($0.key.utf8) }, results[1].unconsumedLegacyEntries.map { Array($0.key.utf8) })
        XCTAssertEqual(results[1].unconsumedLegacyEntries.map { Array($0.key.utf8) }, results[2].unconsumedLegacyEntries.map { Array($0.key.utf8) })
    }

    func testOwnerV1MigrationEnforcesEntryAndSemanticByteBudgets() throws {
        let scope = try Self.installationScope(15)
        let boundaryKey = String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes)
        let boundary = try Self.entry(boundaryKey, SettingValue(string: ""), scope: scope)
        let accepted = try M15Settings.migrateOwnerV1(
            [boundary], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(accepted.unconsumedLegacyEntries, [boundary])
        XCTAssertThrowsError(try M15LegacySettingEntry(
            key: boundaryKey + "k", value: SettingValue(string: ""), sourceScopeProvenance: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let keys = (0..<16).map { String(format: "u%02d", $0) }
        let provenanceBytes = scope.installationID.rawValue.uuidString.utf8.count
        let fixedBytes = keys.reduce(0) { $0 + $1.utf8.count + provenanceBytes }
        let targetValueBytes = ConfigSnapshot.maximumCompatibilityBytes - fixedBytes
        let maximumStringBytes = SettingValue.maximumStringBytes
        let lengths = Array(repeating: maximumStringBytes, count: 15)
            + [targetValueBytes - maximumStringBytes * 15]
        let exactBudget = try zip(keys, lengths).enumerated().map { index, pair in
            let (key, count) = pair
            let value = index == keys.count - 1
                ? String(repeating: "é", count: count / 2)
                : String(repeating: "v", count: count)
            return try Self.entry(key, SettingValue(string: value), scope: scope)
        }
        let exactResult = try M15Settings.migrateOwnerV1(
            exactBudget, sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(exactResult.unconsumedLegacyEntries.count, 16)

        var overBudget = exactBudget
        let lastKey = keys[keys.count - 1]
        overBudget[overBudget.count - 1] = try Self.entry(
            lastKey, SettingValue(string: String(repeating: "é", count: lengths[lengths.count - 1] / 2) + "v"), scope: scope
        )
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            overBudget, sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let countBoundary = try (0..<M15Settings.maximumLegacyEntries).map { index in
            try Self.entry("opaque-\(index)", SettingValue(string: ""), scope: scope)
        }
        XCTAssertEqual(try M15Settings.migrateOwnerV1(
            countBoundary, sourceSchema: .ownerV1(1), destinationScope: scope
        ).unconsumedLegacyEntries.count, M15Settings.maximumLegacyEntries)
        let overCount = countBoundary + [try Self.entry("opaque-extra", SettingValue(string: ""), scope: scope)]
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            overCount, sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let maximumMultibyte = try SettingValue(string: String(repeating: "é", count: 2_048))
        XCTAssertEqual(maximumMultibyte.boundedUTF8ByteCount, SettingValue.maximumStringBytes)
        XCTAssertThrowsError(try SettingValue(string: String(repeating: "é", count: 2_049))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testOwnerV1BoundsCollectionStructureAndMixedSemanticPayloads() throws {
        let scope = try Self.installationScope(0x19)

        let emptyList = try SettingValue(stringList: [])
        let emptyElementList = try SettingValue(stringList: ["", "", ""])
        let maximumEmptyList = try SettingValue(stringList: Array(repeating: "", count: SettingValue.maximumListCount))
        XCTAssertEqual(emptyList.boundedUTF8ByteCount, 0)
        XCTAssertEqual(emptyElementList.boundedUTF8ByteCount, 0)
        XCTAssertEqual(maximumEmptyList.stringListValue?.count, SettingValue.maximumListCount)
        XCTAssertThrowsError(try SettingValue(stringList: Array(repeating: "", count: SettingValue.maximumListCount + 1))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let exactKey = String(repeating: "k", count: SettingMapEntry.maximumKeyBytes)
        let exactValue = String(repeating: "v", count: SettingMapEntry.maximumValueBytes)
        XCTAssertNoThrow(try SettingMapEntry(key: exactKey, value: exactValue))
        XCTAssertThrowsError(try SettingMapEntry(key: exactKey + "k", value: "")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try SettingMapEntry(key: "valid", value: exactValue + "v")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let multibyteEntry = try SettingMapEntry(key: "é", value: "Ω\"value")
        XCTAssertEqual(multibyteEntry.key.utf8.count, 2)
        XCTAssertEqual(multibyteEntry.value.utf8.count, 8)

        let maximumMapEntries = try (0..<SettingStringMap.maximumEntries).map {
            try SettingMapEntry(key: "k\($0)", value: "")
        }
        let maximumMap = try SettingStringMap(entries: maximumMapEntries)
        XCTAssertEqual(maximumMap.entries.count, SettingStringMap.maximumEntries)
        XCTAssertEqual(try SettingStringMap(entries: []).entries, [])
        XCTAssertThrowsError(try SettingStringMap(entries: maximumMapEntries + [
            try SettingMapEntry(key: "over-limit", value: "")
        ])) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let maximumListEntries = try (0..<M15Settings.maximumLegacyEntries).map { index in
            try Self.entry(
                "empty-list-\(index)",
                SettingValue(stringList: Array(repeating: "", count: SettingValue.maximumListCount)),
                scope: scope
            )
        }
        let structurallyBounded = try M15Settings.migrateOwnerV1(
            maximumListEntries, sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(structurallyBounded.unconsumedLegacyEntries.count, M15Settings.maximumLegacyEntries)
        XCTAssertTrue(structurallyBounded.unconsumedLegacyEntries.allSatisfy {
            $0.value.stringListValue?.count == SettingValue.maximumListCount
        })

        let emptyValueMaximumMap = SettingValue(stringMap: maximumMap)
        let mapsExceedingAggregate = try (0..<4).map { index in
            try Self.entry("map-\(index)", emptyValueMaximumMap, scope: scope)
        }
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            mapsExceedingAggregate, sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testOwnerV1MixedCollectionPayloadAcceptsExactBudgetAndRejectsOneByteOver() throws {
        let scope = try Self.installationScope(0x1A)
        let keys = (0..<17).map { "é-mixed-\($0)" }
        let provenanceBytes = scope.installationID.rawValue.uuidString.utf8.count
        let fixedBytes = keys.reduce(0) { $0 + $1.utf8.count + provenanceBytes }
        let maximumStrings = 15
        let mapBytes = "map".utf8.count
        let finalStringBytes = ConfigSnapshot.maximumCompatibilityBytes
            - fixedBytes - maximumStrings * SettingValue.maximumStringBytes - mapBytes
        XCTAssertGreaterThan(finalStringBytes, 0)
        XCTAssertLessThanOrEqual(finalStringBytes, SettingValue.maximumStringBytes)

        var entries = try (0..<maximumStrings).map { index in
            try Self.entry(
                keys[index],
                SettingValue(string: String(repeating: "x", count: SettingValue.maximumStringBytes)),
                scope: scope
            )
        }
        entries.append(try Self.entry(keys[15], SettingValue(stringList: ["", ""]), scope: scope))
        entries.append(try Self.entry(
            keys[16],
            SettingValue(string: String(repeating: "y", count: finalStringBytes)),
            scope: scope
        ))
        let exactBudget = try M15Settings.migrateOwnerV1(
            entries, sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(exactBudget.unconsumedLegacyEntries.count, 17)

        let mixedMap = try SettingValue(stringMap: SettingStringMap(entries: [
            try SettingMapEntry(key: "map", value: "")
        ]))
        entries[15] = try Self.entry(keys[15], mixedMap, scope: scope)
        let exactWithMap = try M15Settings.migrateOwnerV1(
            entries, sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(exactWithMap.unconsumedLegacyEntries.count, 17)
        let permutations = [
            entries,
            Array(entries.reversed()),
            entries.enumerated()
                .sorted { ($0.offset * 7) % entries.count < ($1.offset * 7) % entries.count }
                .map { $0.element }
        ]
        let permutedResults = try permutations.map {
            try M15Settings.migrateOwnerV1($0, sourceSchema: .ownerV1(1), destinationScope: scope)
        }
        for result in permutedResults.dropFirst() {
            XCTAssertEqual(result, exactWithMap)
        }

        entries[16] = try Self.entry(
            keys[16],
            SettingValue(string: String(repeating: "y", count: finalStringBytes) + "z"),
            scope: scope
        )
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            entries, sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testPublicSnapshotAndStringMapConstructorsEnforceCollectionCountBoundaries() throws {
        let scope = try Self.configurationScope(0x1B)
        let maximumSettings = try (1...ConfigSnapshot.maximumSettings).map { index in
            ConfigurationSetting(
                identity: SettingIdentity(
                    id: try SettingID(String(format: "SET-%03d", index)),
                    scope: scope
                ),
                value: SettingValue(boolean: false),
                businessOwner: .notifications
            )
        }
        let maximumCompatibility = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try ConfigurationCompatibilityEntry(legacyKey: "opaque-\(index)", value: SettingValue(boolean: true))
        }
        let maximumSnapshot = try Self.configurationSnapshot(
            scope: scope, settings: maximumSettings, compatibilityEntries: maximumCompatibility
        )
        XCTAssertEqual(maximumSnapshot.settings.count, ConfigSnapshot.maximumSettings)
        XCTAssertEqual(maximumSnapshot.compatibilityEntries.count, ConfigSnapshot.maximumCompatibilityEntries)

        let tooManySettings = maximumSettings + [ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-513"), scope: scope),
            value: SettingValue(boolean: false),
            businessOwner: .notifications
        )]
        XCTAssertThrowsError(try Self.configurationSnapshot(
            scope: scope, settings: tooManySettings, compatibilityEntries: []
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let tooManyCompatibility = maximumCompatibility + [
            try ConfigurationCompatibilityEntry(legacyKey: "opaque-extra", value: SettingValue(boolean: true))
        ]
        XCTAssertThrowsError(try Self.configurationSnapshot(
            scope: scope, settings: [], compatibilityEntries: tooManyCompatibility
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testM02M18SchemaRejectsSET072AndItsHistoricalKeyAtomically() throws {
        let scope = try Self.configurationScope(0x1C)
        let current = try Self.configurationSnapshot(scope: scope, settings: [], compatibilityEntries: [])
        let generations = ContextGenerations()
        let schema = try M18Settings.configurationSchema()
        XCTAssertFalse(schema.registry.descriptors.contains { $0.id.rawValue == M15Settings.set072 })
        XCTAssertFalse(schema.registry.descriptors.contains { $0.aliases.contains(M15Settings.legacyKey) })

        let context = try Self.configurationContext(scope: scope, revision: current.revision, suffix: 0x1D)
        let identifiers = [M15Settings.set072, M15Settings.legacyKey]
        for identifier in identifiers {
            let candidate = try ConfigurationCandidate(
                scope: scope,
                baseSnapshotID: current.id,
                context: context,
                entries: [try SettingCandidateEntry(identifier: identifier, value: .boolean(true))]
            )
            let validation = try schema.validate(
                candidate,
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: generations,
                at: Date()
            )
            XCTAssertEqual(validation.status, .invalid)
            XCTAssertNil(validation.proposedSnapshot)
            XCTAssertNil(validation.proposedSnapshotID)
            XCTAssertTrue(validation.issues.contains { $0.code == .unknownIdentifier })
        }

        let reset = try ConfigurationCandidate(
            scope: scope,
            baseSnapshotID: current.id,
            context: context,
            entries: [try SettingCandidateEntry.reset(M15Settings.set072)]
        )
        let resetValidation = try schema.validate(
            reset,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: generations,
            at: Date()
        )
        XCTAssertEqual(resetValidation.status, .invalid)
        XCTAssertNil(resetValidation.proposedSnapshot)
        XCTAssertTrue(resetValidation.issues.contains { $0.code == .unknownIdentifier })

        let mixed = try ConfigurationCandidate(
            scope: scope,
            baseSnapshotID: current.id,
            context: context,
            entries: [
                try SettingCandidateEntry(identifier: M18Settings.verboseOperationsLoggingSettingID, value: .boolean(true)),
                try SettingCandidateEntry(identifier: M15Settings.set072, value: .boolean(true))
            ]
        )
        let mixedValidation = try schema.validate(
            mixed,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: generations,
            at: Date()
        )
        XCTAssertEqual(mixedValidation.status, .invalid)
        XCTAssertNil(mixedValidation.proposedSnapshot)
        XCTAssertTrue(mixedValidation.issues.contains { $0.code == .unknownIdentifier })
        XCTAssertEqual(current.revision.rawValue, 1)
        XCTAssertNil(current.setting(try SettingID(M15Settings.set072)))
    }

    func testAbsentAndExplicitMarkerRemainIndependentAlongsideUnknownEntries() throws {
        let scope = try Self.installationScope(0x1E)
        let unknown = try Self.entry("future-owner-value", SettingValue(integer: 9), scope: scope)

        let unknownOnly = try M15Settings.migrateOwnerV1(
            [unknown], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertNil(unknownOnly.presentedLaunchReminderNotification)
        XCTAssertNil(try unknownOnly.persistedState(ownerRevision: M15OwnerStateRevision(rawValue: 1)))
        XCTAssertEqual(unknownOnly.unconsumedLegacyEntries, [unknown])

        for marker in [false, true] {
            let entry = try Self.entry(M15Settings.legacyKey, SettingValue(boolean: marker), scope: scope)
            let result = try M15Settings.migrateOwnerV1(
                [unknown, entry], sourceSchema: .ownerV1(1), destinationScope: scope
            )
            XCTAssertEqual(result.presentedLaunchReminderNotification, marker)
            XCTAssertEqual(try result.persistedState(ownerRevision: M15OwnerStateRevision(rawValue: 2))?
                .presentedLaunchReminderNotification, marker)
            XCTAssertEqual(result.unconsumedLegacyEntries, [unknown])
        }
    }

    func testOwnerStateDiagnosticsAndFailuresRedactInstallationAndLegacySentinels() throws {
        let privateScope = try Self.installationScope(0xA1)
        let privateSentinel = "PRIVATE_M15_VALUE_4C8F"
        let privateKey = "PRIVATE_M15_KEY_91B2"
        let privateListSentinel = "PRIVATE_M15_LIST_62F0"
        let privateMapKey = "PRIVATE_M15_MAP_KEY_03C1"
        let privateMapValue = "PRIVATE_M15_MAP_VALUE_774B"
        let unknown = try Self.entry(privateKey, SettingValue(string: privateSentinel), scope: privateScope)
        let unknownList = try Self.entry(
            "opaque-list",
            SettingValue(stringList: [privateListSentinel]),
            scope: privateScope
        )
        let unknownMap = try Self.entry(
            "opaque-map",
            SettingValue(stringMap: SettingStringMap(entries: [try SettingMapEntry(
                key: privateMapKey,
                value: privateMapValue
            )])),
            scope: privateScope
        )
        let migration = try M15Settings.migrateOwnerV1(
            [unknown, unknownList, unknownMap], sourceSchema: .ownerV1(1), destinationScope: privateScope
        )
        let state = try Self.state(scope: privateScope, ownerRevision: 1, value: true)
        let schema = try Self.storeSchema(0xB1)
        let revision = try Self.storeRevision(schema: schema, scope: privateScope, value: 2)
        let projection = try M15Settings.project(
            state: state, expectedScope: privateScope, schema: schema, storeRevision: revision
        )

        let diagnostics = [
            String(describing: unknown), String(reflecting: unknown),
            String(describing: unknownList), String(reflecting: unknownList),
            String(describing: unknownMap), String(reflecting: unknownMap),
            String(describing: unknownMap.value), String(reflecting: unknownMap.value),
            String(describing: migration), String(reflecting: migration),
            String(describing: state), String(reflecting: state),
            String(describing: projection), String(reflecting: projection),
            String(describing: try M15Settings.ownerSettingDescriptor()),
            String(reflecting: try M15Settings.ownerSettingDescriptor())
        ].joined(separator: "\n")
        XCTAssertFalse(diagnostics.contains(privateSentinel))
        XCTAssertFalse(diagnostics.contains(privateKey))
        XCTAssertFalse(diagnostics.contains(privateListSentinel))
        XCTAssertFalse(diagnostics.contains(privateMapKey))
        XCTAssertFalse(diagnostics.contains(privateMapValue))
        XCTAssertFalse(diagnostics.contains(privateScope.installationID.rawValue.uuidString))

        let foreign = try Self.installationScope(0xA2)
        let wrongProvenance = try Self.entry("opaque", SettingValue(stringList: [privateListSentinel]), scope: foreign)
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [wrongProvenance], sourceSchema: .ownerV1(1), destinationScope: privateScope
        )) { error in
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
            XCTAssertFalse(String(describing: error).contains(privateListSentinel))
            XCTAssertFalse(String(reflecting: error).contains(privateKey))
            XCTAssertFalse(String(reflecting: error).contains(foreign.installationID.rawValue.uuidString))
        }

        let invalidRecognized = try Self.entry(
            M15Settings.legacyKey,
            SettingValue(string: privateSentinel),
            scope: privateScope
        )
        XCTAssertThrowsError(try M15Settings.migrateOwnerV1(
            [invalidRecognized], sourceSchema: .ownerV1(1), destinationScope: privateScope
        )) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
            XCTAssertFalse(String(describing: error).contains(privateSentinel))
            XCTAssertFalse(String(reflecting: error).contains(privateSentinel))
        }
    }

    private static func entry(_ key: String, _ value: SettingValue, scope: Scope?) throws -> M15LegacySettingEntry {
        try M15LegacySettingEntry(key: key, value: value, sourceScopeProvenance: scope)
    }

    private static func state(scope: Scope, ownerRevision: UInt64, value: Bool) throws -> M15LaunchReminderState {
        try M15LaunchReminderState(
            scope: scope,
            ownerRevision: M15OwnerStateRevision(rawValue: ownerRevision),
            presentedLaunchReminderNotification: value
        )
    }

    private static func installationScope(_ suffix: UInt8) throws -> Scope {
        try Scope(installationID: installationID(suffix))
    }

    private static func installationID(_ suffix: UInt8) -> InstallationID {
        InstallationID(rawValue: uuid(suffix))
    }

    private static func configurationScope(_ suffix: UInt8) throws -> SettingScope {
        try SettingScope(installationID: InstallationID(rawValue: uuid(suffix)))
    }

    private static func configurationSnapshot(
        scope: SettingScope,
        settings: [ConfigurationSetting],
        compatibilityEntries: [ConfigurationCompatibilityEntry]
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 1)
            ),
            scope: scope,
            settings: settings,
            compatibilityEntries: compatibilityEntries
        )
    }

    private static func configurationContext(
        scope: SettingScope,
        revision: ConfigurationRevision,
        suffix: UInt8
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: uuid(suffix)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
    }

    private static func accountID(_ suffix: UInt8) -> AccountID {
        AccountID(rawValue: uuid(suffix))
    }

    private static func storeSchema(_ suffix: UInt8) throws -> StoreSchema {
        try StoreSchema(id: StoreSchemaID(rawValue: uuid(suffix)), version: 1, minimumReadableVersion: 1)
    }

    private static func storeRevision(
        schema: StoreSchema,
        scope: Scope,
        value: UInt64
    ) throws -> StoreRevision {
        try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: scope,
            generations: ContextGenerations(),
            value: value
        )
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}
