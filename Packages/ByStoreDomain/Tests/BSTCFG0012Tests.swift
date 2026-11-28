import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0012Tests: XCTestCase {
    func testM18DescriptorsMatchTheAcceptedOwnershipAndEffects() throws {
        let descriptors = try M18Settings.configurationDescriptors()
        let registry = try M18Settings.configurationRegistry()
        let existingIDs = [
            "SET-036", "SET-053", "SET-054", "SET-055", "SET-056", "SET-071", "SET-099"
        ]
        let loggingNumbers = LoggingSettings.firstSettingNumber..<(LoggingSettings.firstSettingNumber + LoggingSettings.settingCount)
        let loggingIDs = loggingNumbers.map { "SET-\($0)" }
        XCTAssertEqual(descriptors.map { $0.id.rawValue }, existingIDs + loggingIDs)
        XCTAssertEqual(registry.descriptors, descriptors)

        let expected: [(String, String, Bool, Bool?)] = [
            ("SET-036", "isRotateLogsOnStartupEnabled", true, nil),
            ("SET-053", "isVerboseOperationsLoggingEnabled", false, nil),
            ("SET-054", "isAltSignVerboseLoggingEnabled", false, nil),
            ("SET-055", "isSideStoreVerboseLoggingEnabled", false, nil),
            ("SET-056", "isMinimuxerVerboseLoggingEnabled", false, nil),
            ("SET-071", "isDebugModeEnabled", true, false),
            ("SET-099", "isAltWidgetVerboseLoggingEnabled", true, false)
        ]
        for (descriptor, tuple) in zip(descriptors.prefix(expected.count), expected) {
            XCTAssertEqual(descriptor.id.rawValue, tuple.0)
            XCTAssertEqual(descriptor.aliases, [tuple.1])
            XCTAssertEqual(descriptor.valueKind, .boolean)
            XCTAssertEqual(descriptor.upstreamDefault, .value(SettingValue(boolean: tuple.2)))
            XCTAssertEqual(
                descriptor.acceptedOverride,
                tuple.3.map { .value(SettingValue(boolean: $0)) } ?? .absent
            )
            XCTAssertEqual(descriptor.effectiveDefault, .value(SettingValue(boolean: tuple.3 ?? tuple.2)))
            XCTAssertEqual(descriptor.definition.allowedValues, [
                SettingValue(boolean: false), SettingValue(boolean: true)
            ])
            XCTAssertEqual(descriptor.businessOwner, .diagnostics)
            XCTAssertEqual(descriptor.writer, .configuration)
            XCTAssertEqual(descriptor.scopes, [.global])
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping)
            XCTAssertEqual(descriptor.definition.effect, .applyLive)
            XCTAssertEqual(descriptor.definition.transition, .none)
            XCTAssertTrue(descriptor.definition.requiresExplicitAuthorization)
            XCTAssertFalse(descriptor.isSensitive)
        }
    }

    func testAbsentValuesResolveToSourceOrAcceptedDefaultsInImmutableProjection() throws {
        let fixture = try M18SettingsFixture()
        let snapshot = try fixture.snapshot(revision: 5)
        let projection = try M18GlobalConfiguration(
            snapshot: snapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: snapshot.revision
        )

        XCTAssertTrue(projection.isRotateLogsOnStartupEnabled)
        XCTAssertFalse(projection.isVerboseOperationsLoggingEnabled)
        XCTAssertFalse(projection.isAltSignVerboseLoggingEnabled)
        XCTAssertFalse(projection.isSideStoreVerboseLoggingEnabled)
        XCTAssertFalse(projection.isMinimuxerVerboseLoggingEnabled)
        XCTAssertFalse(projection.isDebugModeEnabled, "byStore explicitly overrides the source's launch-forced true value.")
        XCTAssertFalse(projection.isAltWidgetVerboseLoggingEnabled, "byStore explicitly overrides the source's true default.")
        XCTAssertEqual(projection.scope, fixture.globalScope)
        XCTAssertEqual(projection.revision, ConfigurationRevision(rawValue: 5))
        XCTAssertFalse(projection.operationLogging.masterSwitchEnabled)
        XCTAssertFalse(projection.operationLogging.isOperationLoggingEnabled(for: .installApp))
        XCTAssertTrue(projection.operationLogging.enabledSteps.isEmpty)

        let changed = try fixture.snapshot(revision: 6, settings: [
            fixture.setting(M18Settings.verboseOperationsLoggingSettingID, SettingValue(boolean: true))
        ])
        let nextProjection = try M18GlobalConfiguration(
            snapshot: changed,
            expectedScope: fixture.globalScope,
            expectedRevision: changed.revision
        )
        XCTAssertTrue(nextProjection.isVerboseOperationsLoggingEnabled)
        XCTAssertFalse(projection.isVerboseOperationsLoggingEnabled, "A frozen projection does not change with a later snapshot.")
        XCTAssertEqual(snapshot.revision, ConfigurationRevision(rawValue: 5))
        XCTAssertEqual(snapshot.settings, [])
    }

    func testEverySettingAcceptsBothBooleanValuesThroughItsExactAlias() throws {
        let fixture = try M18SettingsFixture()
        let current = try fixture.snapshot(revision: 10)
        let schema = try M18Settings.configurationSchema()

        for descriptor in try M18Settings.configurationDescriptors() {
            let alias = try XCTUnwrap(descriptor.aliases.first)
            for value in [false, true] {
                let candidate = try fixture.candidate(against: current, entries: [
                    SettingCandidateEntry(identifier: alias, value: .boolean(value))
                ])
                let result = try schema.validate(
                    candidate,
                    against: current,
                    expectedRevision: current.revision.rawValue,
                    currentGenerations: ContextGenerations(),
                    at: fixture.now
                )
                XCTAssertTrue(result.isValid, "\(descriptor.id.rawValue) should accept Boolean \(value).")
                let proposed = try XCTUnwrap(result.proposedSnapshot)
                XCTAssertEqual(proposed.revision.rawValue, 11)
                XCTAssertEqual(
                    proposed.setting(descriptor.id)?.value,
                    SettingValue(boolean: value)
                )
                XCTAssertEqual(proposed.setting(descriptor.id)?.businessOwner, .diagnostics)
                XCTAssertEqual(current.revision.rawValue, 10)
                XCTAssertTrue(current.settings.isEmpty)
            }
        }
    }

    func testSchemaRejectsWrongTypesUnknownIDsDuplicatesAndAliasConflictsAtomically() throws {
        let fixture = try M18SettingsFixture()
        let current = try fixture.snapshot(revision: 20)
        let schema = try M18Settings.configurationSchema()
        let invalidEntries: [[SettingCandidateEntry]] = [
            [try SettingCandidateEntry(identifier: "SET-053", value: .string("true"))],
            [try SettingCandidateEntry(identifier: "SET-998", value: .boolean(true))],
            [
                try SettingCandidateEntry(identifier: "SET-053", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "SET-053", value: .boolean(false))
            ],
            [
                try SettingCandidateEntry(identifier: "SET-053", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "isVerboseOperationsLoggingEnabled", value: .boolean(true))
            ],
            [
                try SettingCandidateEntry(identifier: "isRotateLogsOnStartupEnabled", value: .boolean(false)),
                try SettingCandidateEntry(identifier: "SET-053", value: .string("not-a-boolean"))
            ]
        ]

        for entries in invalidEntries {
            let result = try schema.validate(
                fixture.candidate(against: current, entries: entries),
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: ContextGenerations(),
                at: fixture.now
            )
            XCTAssertFalse(result.isValid)
            XCTAssertNil(result.proposedSnapshot)
            XCTAssertTrue(result.normalizedChanges.isEmpty)
            XCTAssertTrue(current.settings.isEmpty)
            XCTAssertEqual(current.revision.rawValue, 20)
        }
    }

    func testProjectionRejectsWrongScopeOwnerTypeSchemaAndStaleRevision() throws {
        let fixture = try M18SettingsFixture()
        let valid = try fixture.snapshot(revision: 30)
        XCTAssertThrowsError(try M18GlobalConfiguration(
            snapshot: valid,
            expectedScope: fixture.deviceScope,
            expectedRevision: valid.revision
        ))
        XCTAssertThrowsError(try M18GlobalConfiguration(
            snapshot: valid,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 29)
        ))

        let wrongOwner = try fixture.snapshot(revision: 31, settings: [
            fixture.setting(
                M18Settings.verboseOperationsLoggingSettingID,
                SettingValue(boolean: true),
                owner: .operations
            )
        ])
        XCTAssertThrowsError(try M18GlobalConfiguration(
            snapshot: wrongOwner,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongOwner.revision
        ))

        let wrongType = try fixture.snapshot(revision: 32, settings: [
            fixture.setting(M18Settings.verboseOperationsLoggingSettingID, SettingValue(string: "true"))
        ])
        XCTAssertThrowsError(try M18GlobalConfiguration(
            snapshot: wrongType,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongType.revision
        ))

        let wrongSchema = try fixture.snapshot(revision: 33, schemaVersion: SettingSchema.v1Version + 1)
        XCTAssertThrowsError(try M18GlobalConfiguration(
            snapshot: wrongSchema,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongSchema.revision
        ))
    }

    func testCompleteSchemaRejectsInvalidUnrelatedRowWhileM18ProjectionRemainsOwnerScoped() throws {
        let fixture = try M18SettingsFixture()
        let m18Rows = try M18Settings.configurationDescriptors().compactMap { descriptor -> ConfigurationSetting? in
            guard case .value(let value) = descriptor.effectiveDefault else { return nil }
            return try fixture.setting(descriptor.id.rawValue, value)
        }
        let unrelatedID = try SettingID("SET-997")
        let unrelatedDescriptor = try SettingDescriptor(
            id: unrelatedID,
            valueKind: .boolean,
            upstreamDefault: .value(SettingValue(boolean: false)),
            businessOwner: .application,
            scopes: [.global],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        )
        let completeSchema = try SettingSchema(descriptors:
            M18Settings.configurationDescriptors() + [unrelatedDescriptor]
        )
        let snapshot = try fixture.snapshot(revision: 34, settings: m18Rows + [
            fixture.setting(unrelatedID.rawValue, SettingValue(string: "invalid-for-unrelated-setting"), owner: .application)
        ])

        XCTAssertNoThrow(try M18GlobalConfiguration(
            snapshot: snapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: snapshot.revision
        ), "M18 projects its own seven values and leaves whole-snapshot integrity to M02.")
        XCTAssertEqual(completeSchema.validateSnapshot(snapshot).map(\.code), [.existingValueTypeMismatch])
        XCTAssertEqual(completeSchema.validateSnapshot(snapshot).first?.settingID, unrelatedID)
    }

    func testConfigurationChangePlanRoutesOnlyLiveM18EffectWithoutRestart() throws {
        let fixture = try M18SettingsFixture()
        let current = try fixture.snapshot(revision: 40)
        let id = try SettingID(M18Settings.altSignVerboseLoggingSettingID)
        let context = try fixture.context(for: current)
        let draft = try ConfigDraft(
            scope: fixture.globalScope,
            baseSnapshotID: current.id,
            context: context,
            changes: [SettingChange.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: id, scope: fixture.globalScope)
            )]
        )
        let definitions = Dictionary(uniqueKeysWithValues: try M18Settings.configurationDescriptors().map {
            ($0.id, $0.definition)
        })
        let validation = try draft.validate(
            against: current,
            definitions: definitions,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        let plan = try ChangePlan(id: M18SettingsFixture.uuid(20), validation: validation)

        XCTAssertEqual(validation.affectedOwners, [.diagnostics])
        XCTAssertEqual(validation.effects, [.applyLive])
        XCTAssertEqual(validation.transitions, [.none])
        XCTAssertTrue(plan.requiresExplicitAuthorization)
        XCTAssertEqual(plan.validation.changes.count, 1)
        XCTAssertEqual(current.settings, [])
        XCTAssertEqual(current.revision.rawValue, 40)
    }

    func testMigrationMapsAllAliasesDeterministicallyAndRetainsUnknownValuesInertly() throws {
        let fixture = try M18SettingsFixture()
        let descriptors = try M18Settings.configurationDescriptors()
        let knownEntries = try descriptors.enumerated().map { index, descriptor in
            try M18LegacySettingEntry(
                key: XCTUnwrap(descriptor.aliases.first),
                value: SettingValue(boolean: index.isMultiple(of: 2))
            )
        }
        let privateKey = "legacy-private-diagnostic-token"
        let privateValue = try SettingValue(string: "private-legacy-value")
        let unknown = try M18LegacySettingEntry(key: privateKey, value: privateValue)
        let input = knownEntries + [unknown]

        let migrated = try M18Settings.migrateConfiguration(
            input,
            sourceSchema: .unversionedUserDefaults,
            globalScope: fixture.globalScope
        )
        let replayed = try M18Settings.migrateConfiguration(
            input,
            sourceSchema: .unversionedUserDefaults,
            globalScope: fixture.globalScope
        )

        XCTAssertEqual(migrated, replayed)
        XCTAssertEqual(migrated.schemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(migrated.settings.count, 47)
        let expectedMigratedIDs = [
            "SET-036", "SET-053", "SET-054", "SET-055", "SET-056", "SET-071", "SET-099"
        ] + (LoggingSettings.firstSettingNumber..<(LoggingSettings.firstSettingNumber + LoggingSettings.settingCount))
            .map { "SET-\($0)" }
        XCTAssertEqual(migrated.migratedSettingIDs.map(\.rawValue), expectedMigratedIDs)
        XCTAssertTrue(migrated.settings.allSatisfy {
            $0.identity.scope == fixture.globalScope && $0.businessOwner == .diagnostics
        })
        XCTAssertEqual(migrated.unconsumedLegacyEntries, [unknown])
        XCTAssertEqual(migrated.unconsumedLegacyKeys, [privateKey])
        for text in [
            String(describing: unknown), String(reflecting: unknown),
            String(describing: migrated), String(reflecting: migrated)
        ] {
            XCTAssertFalse(text.contains(privateKey))
            XCTAssertFalse(text.contains("private-legacy-value"))
        }
    }

    func testMigrationIsEquivalentForOriginalReversedAndDeterministicallyShuffledEntries() throws {
        let fixture = try M18SettingsFixture()
        let descriptors = try M18Settings.configurationDescriptors()
        let knownEntries = try descriptors.enumerated().map { index, descriptor in
            try M18LegacySettingEntry(
                key: XCTUnwrap(descriptor.aliases.first),
                value: SettingValue(boolean: index.isMultiple(of: 2))
            )
        }
        let unknownEntries = [
            try M18LegacySettingEntry(key: "legacy-inert-z", value: SettingValue(string: "unknown-z")),
            try M18LegacySettingEntry(key: "legacy-inert-a", value: SettingValue(boolean: true))
        ]
        let original = [
            knownEntries[0], unknownEntries[0], knownEntries[1], knownEntries[2],
            unknownEntries[1], knownEntries[3], knownEntries[4], knownEntries[5], knownEntries[6]
        ]
        let reversed = Array(original.reversed())
        let shuffleIndices = [4, 0, 8, 2, 6, 1, 7, 3, 5]
        let shuffled = shuffleIndices.map { original[$0] }
        XCTAssertEqual(Set(shuffleIndices).count, original.count)
        XCTAssertEqual(shuffled.count, original.count)

        let results = try [original, reversed, shuffled].map {
            try M18Settings.migrateConfiguration(
                $0,
                sourceSchema: .unversionedUserDefaults,
                globalScope: fixture.globalScope
            )
        }
        let expected = try XCTUnwrap(results.first)
        for result in results.dropFirst() {
            XCTAssertEqual(result, expected, "The complete migration result must not depend on source ordering.")
            XCTAssertEqual(result.settings, expected.settings)
            XCTAssertEqual(result.unconsumedLegacyEntries, expected.unconsumedLegacyEntries)
            XCTAssertEqual(result.migratedSettingIDs, expected.migratedSettingIDs)
            XCTAssertEqual(result.unconsumedLegacyKeys, expected.unconsumedLegacyKeys)
            XCTAssertEqual(String(describing: result), String(describing: expected))
            XCTAssertEqual(String(reflecting: result), String(reflecting: expected))
        }
    }

    func testMigrationRejectsMalformedConflictingUnsupportedAndWrongScopeInput() throws {
        let fixture = try M18SettingsFixture()
        let malformed = try M18LegacySettingEntry(key: "SET-053", value: SettingValue(string: "true"))
        let aliasConflict = [
            try M18LegacySettingEntry(key: "SET-053", value: SettingValue(boolean: true)),
            try M18LegacySettingEntry(key: "isVerboseOperationsLoggingEnabled", value: SettingValue(boolean: false))
        ]
        let duplicateUnknown = [
            try M18LegacySettingEntry(key: "old-unknown", value: SettingValue(boolean: true)),
            try M18LegacySettingEntry(key: "old-unknown", value: SettingValue(boolean: false))
        ]

        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [malformed], sourceSchema: .unversionedUserDefaults, globalScope: fixture.globalScope
        ))
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            aliasConflict, sourceSchema: .version(SettingSchema.v1Version), globalScope: fixture.globalScope
        ))
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            duplicateUnknown, sourceSchema: .version(SettingSchema.v1Version), globalScope: fixture.globalScope
        ))
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [], sourceSchema: .version(SettingSchema.v1Version + 1), globalScope: fixture.globalScope
        ))
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [], sourceSchema: .unversionedUserDefaults, globalScope: fixture.deviceScope
        ))
        XCTAssertThrowsError(try M18LegacySettingEntry(
            key: String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes + 1),
            value: SettingValue(boolean: true)
        ))
    }

    func testMigrationEnforcesCompatibilityEntryAndAggregateByteBounds() throws {
        let fixture = try M18SettingsFixture()
        let maximumCount = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M18LegacySettingEntry(key: "unknown-\(index)", value: SettingValue(boolean: index.isMultiple(of: 2)))
        }
        XCTAssertEqual(
            try M18Settings.migrateConfiguration(
                maximumCount, sourceSchema: .version(SettingSchema.v1Version), globalScope: fixture.globalScope
            ).unconsumedLegacyEntries.count,
            ConfigSnapshot.maximumCompatibilityEntries
        )
        let overCount = maximumCount + [
            try M18LegacySettingEntry(key: "unknown-overflow", value: SettingValue(boolean: true))
        ]
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            overCount, sourceSchema: .version(SettingSchema.v1Version), globalScope: fixture.globalScope
        ))

        func exactBudgetEntries(extraBytes: Int) throws -> [M18LegacySettingEntry] {
            let keys = (0..<16).map { String(format: "k%03d", $0) }
            var valueBytes = ConfigSnapshot.maximumCompatibilityBytes + extraBytes
                - keys.reduce(0) { $0 + $1.utf8.count }
            return try keys.enumerated().map { index, key in
                let bytes = min(SettingValue.maximumStringBytes, valueBytes)
                valueBytes -= bytes
                return try M18LegacySettingEntry(
                    key: key,
                    value: SettingValue(string: String(repeating: "v", count: bytes))
                )
            }
        }
        let atLimit = try exactBudgetEntries(extraBytes: 0)
        let accepted = try M18Settings.migrateConfiguration(
            atLimit, sourceSchema: .version(SettingSchema.v1Version), globalScope: fixture.globalScope
        )
        let totalBytes = accepted.unconsumedLegacyEntries.reduce(0) {
            $0 + $1.key.utf8.count + $1.value.boundedUTF8ByteCount
        }
        XCTAssertEqual(totalBytes, ConfigSnapshot.maximumCompatibilityBytes)

        let overLimit = try exactBudgetEntries(extraBytes: 1)
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            overLimit, sourceSchema: .version(SettingSchema.v1Version), globalScope: fixture.globalScope
        ))
    }

    func testCandidateRejectsStaleRevisionGenerationAndDeadlineWithoutChangingLastGood() throws {
        let fixture = try M18SettingsFixture()
        let current = try fixture.snapshot(revision: 50)
        let schema = try M18Settings.configurationSchema()
        let entries = [try SettingCandidateEntry(identifier: "SET-053", value: .boolean(true))]

        let staleBase = try fixture.candidate(
            against: current,
            entries: entries,
            baseRevision: ConfigurationRevision(rawValue: 49)
        )
        XCTAssertThrowsError(try schema.validate(
            staleBase,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        ))

        let currentCandidate = try fixture.candidate(against: current, entries: entries)
        XCTAssertThrowsError(try schema.validate(
            currentCandidate,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            at: fixture.now
        ))

        let expired = try fixture.candidate(against: current, entries: entries, deadlineOffset: -1)
        XCTAssertThrowsError(try schema.validate(
            expired,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        ))
        XCTAssertTrue(current.settings.isEmpty)
        XCTAssertEqual(current.revision.rawValue, 50)
    }

    func testCancelledValidationPreservesLastGoodSnapshotAndRedactsDiagnostics() async throws {
        let fixture = try M18SettingsFixture()
        let current = try fixture.snapshot(revision: 60)
        let candidate = try fixture.candidate(against: current, entries: [
            SettingCandidateEntry(identifier: "SET-054", value: .boolean(true))
        ])
        let schema = try M18Settings.configurationSchema()
        let gate = M18ValidationGate()
        let task = Task.detached {
            await gate.pause()
            return try schema.validate(
                candidate,
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: ContextGenerations(),
                at: fixture.now
            )
        }

        await gate.waitUntilPaused()
        task.cancel()
        await gate.resume()
        do {
            _ = try await task.value
            XCTFail("Cancelled validation must not produce an accepted candidate.")
        } catch {
            XCTAssertTrue(error is Failure)
            let diagnostic = String(describing: error) + String(reflecting: error)
            XCTAssertFalse(diagnostic.contains("secret"))
        }
        XCTAssertTrue(current.settings.isEmpty)
        XCTAssertEqual(current.revision.rawValue, 60)

        requireM18Sendable(M18LegacySettingEntry.self)
        requireM18Sendable(M18ConfigurationMigration.self)
        requireM18Sendable(M18GlobalConfiguration.self)
    }
}

private struct M18SettingsFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let installationID = Self.uuid(1)
    let deviceID = Self.uuid(2)
    let globalScope: SettingScope
    let deviceScope: SettingScope

    init() throws {
        globalScope = try SettingScope(installationID: InstallationID(rawValue: installationID))
        deviceScope = try SettingScope(
            installationID: InstallationID(rawValue: installationID),
            deviceID: DeviceID(rawValue: deviceID)
        )
    }

    func snapshot(
        revision: UInt64,
        schemaVersion: UInt32 = SettingSchema.v1Version,
        settings: [ConfigurationSetting] = []
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: globalScope.identity,
                schemaVersion: schemaVersion,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: globalScope,
            settings: settings
        )
    }

    func setting(
        _ rawID: String,
        _ value: SettingValue,
        owner: ConfigurationModule = .diagnostics
    ) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(rawID), scope: globalScope),
            value: value,
            businessOwner: owner
        )
    }

    func context(
        scope: SettingScope,
        revision: ConfigurationRevision,
        deadlineOffset: TimeInterval = 300
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: now.addingTimeInterval(deadlineOffset)),
            interactionPolicy: .foreground
        )
    }

    func context(
        for snapshot: ConfigSnapshot,
        deadlineOffset: TimeInterval = 300
    ) throws -> FrozenContext {
        try context(scope: snapshot.scope, revision: snapshot.revision, deadlineOffset: deadlineOffset)
    }

    func candidate(
        against snapshot: ConfigSnapshot,
        entries: [SettingCandidateEntry],
        baseRevision: ConfigurationRevision? = nil,
        deadlineOffset: TimeInterval = 300
    ) throws -> ConfigurationCandidate {
        let revision = baseRevision ?? snapshot.revision
        let baseID = ConfigSnapshotID(
            scope: snapshot.scope.identity,
            schemaVersion: snapshot.schemaVersion,
            revision: revision
        )
        return try ConfigurationCandidate(
            scope: snapshot.scope,
            baseSnapshotID: baseID,
            context: context(scope: snapshot.scope, revision: revision, deadlineOffset: deadlineOffset),
            entries: entries
        )
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private actor M18ValidationGate {
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var readyContinuation: CheckedContinuation<Void, Never>?
    private var isPaused = false

    func pause() async {
        await withCheckedContinuation { continuation in
            pauseContinuation = continuation
            isPaused = true
            readyContinuation?.resume()
            readyContinuation = nil
        }
    }

    func waitUntilPaused() async {
        guard !isPaused else { return }
        await withCheckedContinuation { continuation in
            readyContinuation = continuation
        }
    }

    func resume() {
        pauseContinuation?.resume()
        pauseContinuation = nil
    }
}

private func requireM18Sendable<T: Sendable>(_ type: T.Type) {}
