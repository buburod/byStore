import XCTest
@testable import ByStoreDomain

final class BSTCFG0018Tests: XCTestCase {
    func testSET069DescriptorKeepsM17OwnershipAndExclusiveStartupSemantics() throws {
        let descriptors = try M17Settings.descriptors()
        XCTAssertEqual(descriptors.count, 1)
        let descriptor = try XCTUnwrap(descriptors.first)

        XCTAssertEqual(descriptor.id.rawValue, "SET-069")
        XCTAssertEqual(descriptor.legacyKey, "recreateDatabaseOnNextStart")
        XCTAssertEqual(descriptor.valueKind, .boolean)
        XCTAssertEqual(descriptor.sourceDefault, SettingValue(boolean: false))
        XCTAssertFalse(descriptor.acceptedDefault)
        XCTAssertEqual(descriptor.allowedValues, [SettingValue(boolean: false), SettingValue(boolean: true)])
        XCTAssertEqual(descriptor.businessOwner, .persistenceSecurity)
        XCTAssertEqual(descriptor.writer, .persistenceSecurity)
        XCTAssertEqual(descriptor.scope, .installationGlobal)
        XCTAssertEqual(descriptor.storage, .ownerDatabase)
        XCTAssertEqual(descriptor.privacy, .privateMetadata)
        XCTAssertEqual(descriptor.migration, .ownerV1RevalidateOrReconstruct)
        XCTAssertEqual(descriptor.readConsumer, .persistenceSecurity)
        XCTAssertEqual(descriptor.effect, .internalState)
        XCTAssertEqual(descriptor.restartPolicy, .nextExclusiveStartupOnly)
    }

    func testAbsentAndExplicitDefaultsRemainDistinctFromRequestAndAuthority() throws {
        let scope = try Self.installationScope(1)
        let schema = try Self.storeSchema(2)
        let storeRevision = try Self.storeRevision(schema: schema, scope: scope, value: 3)

        let absent = try M17Settings.project(
            state: nil, expectedScope: scope, schema: schema, storeRevision: storeRevision
        )
        XCTAssertFalse(absent.recreateDatabaseOnNextStart)
        XCTAssertFalse(absent.hasExplicitlyStoredValue)
        XCTAssertNil(absent.ownerRevision)

        let explicitFalse = try Self.state(scope: scope, revision: 1, value: false)
        let falseProjection = try M17Settings.project(
            state: explicitFalse, expectedScope: scope, schema: schema, storeRevision: storeRevision
        )
        XCTAssertFalse(falseProjection.recreateDatabaseOnNextStart)
        XCTAssertTrue(falseProjection.hasExplicitlyStoredValue)
        XCTAssertEqual(falseProjection.ownerRevision?.rawValue, 1)

        let explicitTrue = try Self.state(scope: scope, revision: 1, value: true)
        let trueProjection = try M17Settings.project(
            state: explicitTrue, expectedScope: scope, schema: schema, storeRevision: storeRevision
        )
        XCTAssertTrue(trueProjection.recreateDatabaseOnNextStart)
        XCTAssertTrue(trueProjection.hasExplicitlyStoredValue)
        XCTAssertEqual(try M17Settings.descriptors().first?.effect, .internalState)
    }

    func testOwnerV1MigrationPreservesAbsenceAndExplicitFalse() throws {
        let scope = try Self.installationScope(4)
        let absent = try M17Settings.migrateOwnerV1(
            [], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertNil(absent.recreateDatabaseOnNextStart)
        XCTAssertNil(try absent.persistedState(ownerRevision: M17OwnerStateRevision(rawValue: 1)))

        let entry = try Self.legacyEntry("recreateDatabaseOnNextStart", SettingValue(boolean: false), scope: scope)
        let migrated = try M17Settings.migrateOwnerV1(
            [entry], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(migrated.recreateDatabaseOnNextStart, false)
        let persisted = try XCTUnwrap(try migrated.persistedState(ownerRevision: M17OwnerStateRevision(rawValue: 1)))
        XCTAssertEqual(persisted.recreateDatabaseOnNextStart, false)
        XCTAssertEqual(persisted.scope, scope)
    }

    func testOwnerV1MigrationRejectsWrongTypeVersionScopeAndMissingProvenance() throws {
        let scope = try Self.installationScope(5)
        let otherScope = try Self.installationScope(6)
        let wrongType = try Self.legacyEntry(
            "recreateDatabaseOnNextStart", SettingValue(string: "PRIVATE_VALUE"), scope: scope
        )
        let staleScope = try Self.legacyEntry("recreateDatabaseOnNextStart", SettingValue(boolean: true), scope: otherScope)
        let missingProvenance = try Self.legacyEntry("unrelated", SettingValue(boolean: false), scope: nil)

        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            [wrongType], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            [], sourceSchema: .ownerV1(2), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            [staleScope], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            [missingProvenance], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
    }

    func testOwnerV1MigrationIsPermutationDeterministicAndRetainsUnknownEntriesOpaque() throws {
        let scope = try Self.installationScope(7)
        let input = [
            try Self.legacyEntry("recreateDatabaseOnNextStart", SettingValue(boolean: true), scope: scope),
            try Self.legacyEntry("unknown.private-b", SettingValue(string: "PRIVATE_B"), scope: scope),
            try Self.legacyEntry("unknown.private-a", SettingValue(integer: 42), scope: scope)
        ]
        let reversed = Array(input.reversed())
        let shuffled = [input[1], input[0], input[2]]

        let original = try M17Settings.migrateOwnerV1(input, sourceSchema: .ownerV1(1), destinationScope: scope)
        XCTAssertEqual(original, try M17Settings.migrateOwnerV1(reversed, sourceSchema: .ownerV1(1), destinationScope: scope))
        XCTAssertEqual(original, try M17Settings.migrateOwnerV1(shuffled, sourceSchema: .ownerV1(1), destinationScope: scope))
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.key), ["unknown.private-a", "unknown.private-b"])
        XCTAssertTrue(original.unconsumedLegacyEntries.allSatisfy { $0.sourceScopeProvenance == scope })
        XCTAssertEqual(original.recreateDatabaseOnNextStart, true)
    }

    func testUnknownOwnerV1ValuesRetainEveryBoundedSettingValueKind() throws {
        let scope = try Self.installationScope(71)
        let map = try SettingStringMap(entries: [
            SettingMapEntry(key: "header", value: "välue"),
            SettingMapEntry(key: "empty", value: "")
        ])
        let values: [(String, SettingValue)] = [
            ("unknown-bool", SettingValue(boolean: true)),
            ("unknown-int", SettingValue(integer: 42)),
            ("unknown-decimal", try SettingValue(decimal: 4.25)),
            ("unknown-string", try SettingValue(string: "münchen")),
            ("unknown-date", try SettingValue(date: Date(timeIntervalSinceReferenceDate: 12))),
            ("unknown-list", try SettingValue(stringList: ["", "é", "plain"])),
            ("unknown-map", SettingValue(stringMap: map))
        ]
        let entries = try values.map { key, value in
            try Self.legacyEntry(key, value, scope: scope)
        }

        let migrated = try M17Settings.migrateOwnerV1(
            entries, sourceSchema: .ownerV1(1), destinationScope: scope
        )

        XCTAssertNil(migrated.recreateDatabaseOnNextStart)
        XCTAssertEqual(migrated.unconsumedLegacyEntries.map(\.key), values.map(\.0).sorted())
        for (key, expected) in values {
            XCTAssertEqual(migrated.unconsumedLegacyEntries.first { $0.key == key }?.value, expected)
        }
        XCTAssertEqual(try SettingValue(stringList: []).boundedUTF8ByteCount, 0)
        XCTAssertEqual(SettingValue(stringMap: try SettingStringMap(entries: [])).boundedUTF8ByteCount, 0)
    }

    func testUnknownCollectionPayloadsRemainStructurallyBounded() throws {
        let scope = try Self.installationScope(72)
        let list = try SettingValue(stringList: Array(repeating: "", count: SettingValue.maximumListCount))
        let mapEntries = try (0..<SettingStringMap.maximumEntries).map { index in
            try SettingMapEntry(key: String(format: "k%04d", index), value: "")
        }
        let map = SettingValue(stringMap: try SettingStringMap(entries: mapEntries))
        let entries = [
            try Self.legacyEntry("empty-list-items", list, scope: scope),
            try Self.legacyEntry("empty-map-values", map, scope: scope)
        ]

        let migrated = try M17Settings.migrateOwnerV1(
            entries, sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(migrated.unconsumedLegacyEntries, entries.sorted { $0.key < $1.key })

        XCTAssertThrowsError(try SettingValue(
            stringList: Array(repeating: "", count: SettingValue.maximumListCount + 1)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        let oversizedMap = try (0..<SettingStringMap.maximumEntries + 1).map { index in
            try SettingMapEntry(key: String(format: "k%04d", index), value: "")
        }
        XCTAssertThrowsError(try SettingStringMap(entries: oversizedMap)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testOwnerV1MigrationRejectsDuplicateRecognizedAndUnknownKeys() throws {
        let scope = try Self.installationScope(8)
        let first = try Self.legacyEntry("recreateDatabaseOnNextStart", SettingValue(boolean: false), scope: scope)
        let second = try Self.legacyEntry("recreateDatabaseOnNextStart", SettingValue(boolean: true), scope: scope)
        let unknown = try Self.legacyEntry("private-unknown", SettingValue(string: "x"), scope: scope)

        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            [first, second], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            [unknown, unknown], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        let variant = try Self.legacyEntry("RECREATEDATABASEONNEXTSTART", SettingValue(boolean: true), scope: scope)
        let lowerCaseIsOpaque = try M17Settings.migrateOwnerV1(
            [variant], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertNil(lowerCaseIsOpaque.recreateDatabaseOnNextStart)
        XCTAssertEqual(lowerCaseIsOpaque.unconsumedLegacyEntries, [variant])
    }

    func testUnknownRetentionAcceptsExactSemanticBudgetAndRejectsOneByteOver() throws {
        let scope = try Self.installationScope(9)
        let exact = try Self.budgetEntries(scope: scope, finalValueBytes: 3_360)
        let accepted = try M17Settings.migrateOwnerV1(exact, sourceSchema: .ownerV1(1), destinationScope: scope)
        XCTAssertEqual(accepted.unconsumedLegacyEntries.count, 16)

        let over = try Self.budgetEntries(scope: scope, finalValueBytes: 3_361)
        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            over, sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testMigrationRejectsCountAboveBoundBeforeBuildingRetentionResult() throws {
        let scope = try Self.installationScope(10)
        let entries = try (0..<M17Settings.maximumLegacyEntries + 1).map { index in
            try Self.legacyEntry("unknown-\(index)", SettingValue(boolean: false), scope: scope)
        }
        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            entries, sourceSchema: .ownerV1(1), destinationScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testLegacyKeyAndScalarValueAcceptExactIndividualLimitsAndRejectOneOver() throws {
        let scope = try Self.installationScope(21)
        let maximumKey = String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes)
        let maximumValue = try SettingValue(string: String(repeating: "v", count: SettingValue.maximumStringBytes))
        let maximumEntry = try Self.legacyEntry(maximumKey, maximumValue, scope: scope)
        let accepted = try M17Settings.migrateOwnerV1(
            [maximumEntry], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        XCTAssertEqual(accepted.unconsumedLegacyEntries, [maximumEntry])

        let oversizedKey = String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes + 1)
        XCTAssertThrowsError(try Self.legacyEntry(oversizedKey, SettingValue(boolean: false), scope: scope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try SettingValue(string: String(repeating: "v", count: SettingValue.maximumStringBytes + 1))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testProjectionRejectsCrossInstallationScopeSchemaAndFutureOwnerRevision() throws {
        let scope = try Self.installationScope(11)
        let otherScope = try Self.installationScope(12)
        let schema = try Self.storeSchema(13)
        let revision = try Self.storeRevision(schema: schema, scope: scope, value: 2)
        let state = try Self.state(scope: scope, revision: 3, value: true)

        XCTAssertThrowsError(try M17Settings.project(
            state: state, expectedScope: otherScope, schema: schema, storeRevision: revision
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try M17Settings.project(
            state: state, expectedScope: scope,
            schema: Self.storeSchema(14), storeRevision: revision
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try M17DatabaseMaintenanceState(
            scope: try Scope(installationID: scope.installationID, accountID: AccountID(Self.uuid(15))),
            ownerRevision: M17OwnerStateRevision(rawValue: 1), recreateDatabaseOnNextStart: true
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testProjectionIsHistoricalDTOAndDoesNotAttestPersistedAuthority() throws {
        let scope = try Self.installationScope(73)
        let schema = try Self.storeSchema(74)
        let state = try Self.state(scope: scope, revision: 1, value: true)
        let laterRevision = try Self.storeRevision(schema: schema, scope: scope, value: 50)

        let historical = try M17Settings.project(
            state: state, expectedScope: scope, schema: schema, storeRevision: laterRevision
        )

        XCTAssertEqual(historical.ownerRevision?.rawValue, 1)
        XCTAssertEqual(historical.storeRevision, laterRevision)
        XCTAssertTrue(historical.recreateDatabaseOnNextStart)
        XCTAssertTrue(historical.hasExplicitlyStoredValue)
        XCTAssertEqual(String(describing: historical), "M17DatabaseMaintenanceProjection(<redacted>)")
        XCTAssertEqual(String(reflecting: historical), "M17DatabaseMaintenanceProjection(<redacted>)")
    }

    func testMutationPlanIsM17OwnedScopedAndRevisionBound() throws {
        let scope = try Self.installationScope(16)
        let schema = try Self.storeSchema(17)
        let base = try Self.storeRevision(schema: schema, scope: scope, value: 0)
        let planID = Self.uuid(18)
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(19)),
            attemptID: AttemptID(rawValue: planID)
        )
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        let plan = try M17Settings.makeMutationPlan(
            recreateDatabaseOnNextStart: true,
            replacing: nil,
            expectedRevision: base,
            schema: schema,
            operation: operation,
            planID: planID,
            deadline: deadline
        )
        XCTAssertEqual(plan.owner, .persistenceSecurity)
        XCTAssertEqual(plan.scope, scope)
        XCTAssertEqual(plan.generations, ContextGenerations())
        XCTAssertEqual(plan.mutations.count, 1)
        guard case .upsert(.m17DatabaseMaintenance(let state)) = plan.mutations[0] else {
            return XCTFail("M17 must produce its allowlisted setting record.")
        }
        XCTAssertEqual(state.ownerRevision.rawValue, 1)
        XCTAssertEqual(state.recreateDatabaseOnNextStart, true)
        XCTAssertThrowsError(try OwnerMutationPlan(
            id: planID,
            owner: .configuration,
            operation: operation,
            scope: scope,
            generations: ContextGenerations(),
            deadline: deadline,
            mutations: [.upsert(.m17DatabaseMaintenance(state))]
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let overflow = try Self.state(scope: scope, revision: UInt64.max, value: false)
        XCTAssertThrowsError(try overflow.ownerRevision.successor(scope: scope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testPublicDiagnosticsRedactLegacyIdentifiersAndValues() throws {
        let scope = try Self.installationScope(20)
        let sentinel = "PRIVATE_M17_SENTINEL_92F4"
        let entry = try Self.legacyEntry(sentinel, SettingValue(string: sentinel), scope: scope)
        let migration = try M17Settings.migrateOwnerV1(
            [entry], sourceSchema: .ownerV1(1), destinationScope: scope
        )
        for diagnostic in [String(describing: entry), String(reflecting: entry),
                           String(describing: migration), String(reflecting: migration)] {
            XCTAssertFalse(diagnostic.contains(sentinel))
        }

        let badEntry = try Self.legacyEntry(
            "recreateDatabaseOnNextStart", SettingValue(string: sentinel), scope: scope
        )
        XCTAssertThrowsError(try M17Settings.migrateOwnerV1(
            [badEntry], sourceSchema: .ownerV1(1), destinationScope: scope
        )) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
            XCTAssertFalse(String(describing: error).contains(sentinel))
            XCTAssertFalse(String(reflecting: error).contains(sentinel))
        }
    }

    private static func budgetEntries(scope: Scope, finalValueBytes: Int) throws -> [M17LegacySettingEntry] {
        try (0..<16).map { index in
            let count = index == 15 ? finalValueBytes : 4_096
            let key = String(format: "unknown-%02d", index)
            return try legacyEntry(key, SettingValue(string: String(repeating: "x", count: count)), scope: scope)
        }
    }

    private static func state(scope: Scope, revision: UInt64, value: Bool?) throws -> M17DatabaseMaintenanceState {
        try M17DatabaseMaintenanceState(
            scope: scope,
            ownerRevision: M17OwnerStateRevision(rawValue: revision),
            recreateDatabaseOnNextStart: value
        )
    }

    private static func legacyEntry(_ key: String, _ value: SettingValue, scope: Scope?) throws -> M17LegacySettingEntry {
        try M17LegacySettingEntry(key: key, value: value, sourceScopeProvenance: scope)
    }

    private static func storeSchema(_ ordinal: UInt8) throws -> StoreSchema {
        try StoreSchema(
            id: StoreSchemaID(rawValue: uuid(ordinal)),
            version: 1,
            minimumReadableVersion: 1
        )
    }

    private static func storeRevision(schema: StoreSchema, scope: Scope, value: UInt64) throws -> StoreRevision {
        try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: scope,
            generations: ContextGenerations(),
            value: value
        )
    }

    private static func installationScope(_ ordinal: UInt8) throws -> Scope {
        try Scope(installationID: InstallationID(uuid(ordinal)))
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}
