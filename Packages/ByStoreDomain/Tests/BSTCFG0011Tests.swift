import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0011Tests: XCTestCase {
    func testSET033DescriptorPreservesSourceAndAcceptedDefaultsAndSingleWriter() throws {
        let descriptors = try M12Settings.configurationDescriptors()
        XCTAssertEqual(descriptors.count, 1)
        let descriptor = try XCTUnwrap(descriptors.first)
        let registry = try M12Settings.configurationRegistry()

        XCTAssertEqual(descriptor.id.rawValue, "SET-033")
        XCTAssertEqual(descriptor.aliases, ["skipNonCopyableBackupFiles"])
        XCTAssertEqual(descriptor.valueKind, .boolean)
        XCTAssertEqual(descriptor.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(descriptor.acceptedOverride, .value(SettingValue(boolean: false)))
        XCTAssertEqual(descriptor.defaultOrigin, .acceptedByStoreOverride)
        XCTAssertEqual(descriptor.effectiveDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(descriptor.definition.allowedValues, [
            SettingValue(boolean: false), SettingValue(boolean: true)
        ])
        XCTAssertEqual(descriptor.businessOwner, .dataTransfer)
        XCTAssertEqual(descriptor.writer, .configuration)
        XCTAssertEqual(descriptor.scopes, [.global])
        XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(descriptor.definition.effect, .nextOperation)
        XCTAssertEqual(descriptor.definition.transition, .none)
        XCTAssertEqual(registry.descriptors, descriptors)

        let ownerState = try M12Settings.ownerStateDescriptors()
        let derived = try XCTUnwrap(ownerState.first)
        XCTAssertEqual(derived.id.rawValue, "SET-074")
        XCTAssertEqual(derived.alias, "isLegacyDeactivationSupported")
        XCTAssertEqual(derived.valueKind, .boolean)
        XCTAssertEqual(derived.defaultValue, .value(SettingValue(boolean: false)))
        XCTAssertEqual(derived.owner, .dataTransfer)
        XCTAssertEqual(derived.writer, .dataTransfer)
        XCTAssertEqual(derived.scope, .device)
        XCTAssertEqual(derived.migration, .ownerReconstruction)
        XCTAssertEqual(derived.effect, .none)
        XCTAssertTrue(derived.isDerivedReadOnly)
        XCTAssertNil(registry.descriptor(for: try SettingID("SET-074")))
    }

    func testSET033AbsentAndExplicitValuesProjectFromFrozenGlobalSnapshots() throws {
        let fixture = try M12SettingsFixture()
        let empty = try fixture.snapshot(revision: 5)
        let defaultView = try M12BackupConfiguration(
            snapshot: empty,
            expectedScope: fixture.globalScope,
            expectedRevision: empty.revision
        )
        XCTAssertFalse(defaultView.skipNonCopyableBackupFiles)
        XCTAssertEqual(defaultView.revision, ConfigurationRevision(rawValue: 5))

        let committedTrue = try fixture.snapshot(revision: 6, settings: [
            fixture.setting(SettingValue(boolean: true))
        ])
        let enabled = try M12BackupConfiguration(
            snapshot: committedTrue,
            expectedScope: fixture.globalScope,
            expectedRevision: committedTrue.revision
        )
        XCTAssertTrue(enabled.skipNonCopyableBackupFiles)
        XCTAssertEqual(enabled.scope, fixture.globalScope)

        let committedFalse = try fixture.snapshot(revision: 7, settings: [
            fixture.setting(SettingValue(boolean: false))
        ])
        let disabled = try M12BackupConfiguration(
            snapshot: committedFalse,
            expectedScope: fixture.globalScope,
            expectedRevision: committedFalse.revision
        )
        XCTAssertFalse(disabled.skipNonCopyableBackupFiles)
        XCTAssertEqual(committedTrue.setting(try SettingID("SET-033"))?.value, SettingValue(boolean: true))
        XCTAssertEqual(empty.revision, ConfigurationRevision(rawValue: 5), "Reading does not mutate the active snapshot.")
    }

    func testSET033AliasNormalizesThroughCFGv1AndProducesOnlyNextOperationEffect() throws {
        let fixture = try M12SettingsFixture()
        let current = try fixture.snapshot(revision: 20)
        let schema = try M12Settings.configurationSchema()
        let result = try schema.validate(
            fixture.candidate(against: current, entries: [
                SettingCandidateEntry(identifier: "skipNonCopyableBackupFiles", value: .boolean(true))
            ]),
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        let proposed = try XCTUnwrap(result.proposedSnapshot)
        XCTAssertEqual(proposed.revision.rawValue, 21)
        XCTAssertEqual(proposed.settings.map { $0.identity.id.rawValue }, ["SET-033"])
        XCTAssertEqual(proposed.setting(try SettingID("SET-033"))?.value, SettingValue(boolean: true))
        XCTAssertEqual(proposed.setting(try SettingID("SET-033"))?.businessOwner, .dataTransfer)

        let draft = try ConfigDraft(
            scope: fixture.globalScope,
            baseSnapshotID: current.id,
            context: fixture.context(for: current),
            changes: [SettingChange.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: try SettingID("SET-033"), scope: fixture.globalScope)
            )]
        )
        let plan = try draft.validate(
            against: current,
            definitions: [try SettingID("SET-033"): try XCTUnwrap(M12Settings.configurationDescriptors().first).definition],
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        XCTAssertEqual(plan.affectedOwners, [.dataTransfer])
        XCTAssertEqual(plan.effects, [.nextOperation])
        XCTAssertEqual(plan.transitions, [.none])

        let ownerView = try M12BackupConfiguration(
            snapshot: proposed,
            expectedScope: fixture.globalScope,
            expectedRevision: proposed.revision
        )
        XCTAssertTrue(ownerView.skipNonCopyableBackupFiles)
    }

    func testSET033RejectsMalformedUnknownDuplicateAndConflictingCandidateAtomically() throws {
        let fixture = try M12SettingsFixture()
        let current = try fixture.snapshot(revision: 30)
        let schema = try M12Settings.configurationSchema()
        let invalidCandidates: [[SettingCandidateEntry]] = [
            [try SettingCandidateEntry(identifier: "SET-033", value: .string("true"))],
            [try SettingCandidateEntry(identifier: "SET-999", value: .boolean(true))],
            [
                try SettingCandidateEntry(identifier: "SET-033", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "SET-033", value: .boolean(false))
            ],
            [
                try SettingCandidateEntry(identifier: "SET-033", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "skipNonCopyableBackupFiles", value: .boolean(true))
            ]
        ]

        for entries in invalidCandidates {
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
            XCTAssertEqual(current.settings, [])
            XCTAssertEqual(current.revision.rawValue, 30)
        }
    }

    func testSET033RejectsWrongScopeStaleRevisionAndExpiredCandidate() throws {
        let fixture = try M12SettingsFixture()
        let current = try fixture.snapshot(revision: 40)
        let schema = try M12Settings.configurationSchema()
        let candidate = try fixture.candidate(against: current, entries: [
            SettingCandidateEntry(identifier: "SET-033", value: .boolean(true))
        ])

        XCTAssertThrowsError(try M12BackupConfiguration(
            snapshot: current,
            expectedScope: fixture.deviceScope,
            expectedRevision: current.revision
        ))
        XCTAssertThrowsError(try M12BackupConfiguration(
            snapshot: current,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 39)
        ))

        let staleCandidate = try ConfigurationCandidate(
            scope: fixture.globalScope,
            baseSnapshotID: ConfigSnapshotID(
                scope: fixture.globalScope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 39)
            ),
            context: fixture.context(
                scope: fixture.globalScope,
                revision: ConfigurationRevision(rawValue: 39)
            ),
            entries: candidate.entries
        )
        XCTAssertThrowsError(try schema.validate(
            staleCandidate,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        ))

        XCTAssertThrowsError(try schema.validate(
            candidate,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now.addingTimeInterval(301)
        ))
        XCTAssertEqual(current.settings, [])
        XCTAssertEqual(current.revision.rawValue, 40)
    }

    func testCancelledSchemaValidationPreservesTheLastGoodSnapshot() async throws {
        let fixture = try M12SettingsFixture()
        let current = try fixture.snapshot(revision: 45)
        let candidate = try fixture.candidate(against: current, entries: [
            SettingCandidateEntry(identifier: "SET-033", value: .boolean(true))
        ])
        let schema = try M12Settings.configurationSchema()
        let gate = M12ValidationGate()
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
            XCTFail("Cancelled schema validation must not produce a candidate snapshot.")
        } catch {
            XCTAssertTrue(error is Failure)
        }
        XCTAssertEqual(current.settings, [])
        XCTAssertEqual(current.revision.rawValue, 45)
    }

    func testCommittedProjectionRejectsWrongOwnerTypeAndSchema() throws {
        let fixture = try M12SettingsFixture()
        let wrongOwner = try fixture.snapshot(revision: 50, settings: [
            fixture.setting(SettingValue(boolean: true), owner: .operations)
        ])
        XCTAssertThrowsError(try M12BackupConfiguration(
            snapshot: wrongOwner,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongOwner.revision
        ))

        let wrongType = try fixture.snapshot(revision: 51, settings: [
            fixture.setting(try SettingValue(string: "true"))
        ])
        XCTAssertThrowsError(try M12BackupConfiguration(
            snapshot: wrongType,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongType.revision
        ))

        let wrongSchema = try fixture.snapshot(revision: 52, schemaVersion: SettingSchema.v1Version + 1)
        XCTAssertThrowsError(try M12BackupConfiguration(
            snapshot: wrongSchema,
            expectedScope: fixture.globalScope,
            expectedRevision: wrongSchema.revision
        ))
    }

    func testSET074IsReconstructedAtTheExactOSBoundaryAndNeverAcceptedFromPersistence() throws {
        let fixture = try M12SettingsFixture()
        let pre135 = try M12Settings.migrateOwnerState(
            [], sourceSchema: .unversionedUserDefaults, deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: M12OperatingSystemVersion(major: 13, minor: 4)
        )
        let at135 = try M12Settings.migrateOwnerState(
            [try M12LegacySettingEntry(key: "isLegacyDeactivationSupported", value: SettingValue(boolean: true))],
            sourceSchema: .unversionedUserDefaults, deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: M12OperatingSystemVersion(major: 13, minor: 5)
        )
        let supportedFloor = try M12Settings.migrateOwnerState(
            [try M12LegacySettingEntry(key: "SET-074", value: SettingValue(boolean: true))],
            sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: M12OperatingSystemVersion(major: 15)
        )

        XCTAssertTrue(pre135.deviceState.isLegacyDeactivationSupported)
        XCTAssertFalse(at135.deviceState.isLegacyDeactivationSupported, "Persisted true is stale and is not trusted.")
        XCTAssertFalse(supportedFloor.deviceState.isLegacyDeactivationSupported)
        XCTAssertEqual(supportedFloor.deviceState.scope, fixture.deviceIdentity)
        XCTAssertEqual(supportedFloor.schemaVersion, M12DeviceOwnerState.currentSchemaVersion)
        XCTAssertEqual(supportedFloor.reconstructedDerivedSettingIDs.map(\.rawValue), ["SET-074"])
        XCTAssertEqual(supportedFloor, try M12Settings.migrateOwnerState(
            [try M12LegacySettingEntry(key: "SET-074", value: SettingValue(boolean: true))],
            sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: M12OperatingSystemVersion(major: 15)
        ), "Versioned migration is deterministic across restart/replay.")
    }

    func testSET074MigrationRejectsMalformedDuplicatesUnsupportedVersionAndWrongScope() throws {
        let fixture = try M12SettingsFixture()
        let os = try M12OperatingSystemVersion(major: 15)
        let wrongType = try M12LegacySettingEntry(key: "SET-074", value: SettingValue(string: "true"))
        let duplicateAliases = [
            try M12LegacySettingEntry(key: "SET-074", value: SettingValue(boolean: true)),
            try M12LegacySettingEntry(key: "isLegacyDeactivationSupported", value: SettingValue(boolean: false))
        ]
        XCTAssertThrowsError(try M12Settings.migrateOwnerState(
            [wrongType], sourceSchema: .unversionedUserDefaults, deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        ))
        XCTAssertThrowsError(try M12Settings.migrateOwnerState(
            duplicateAliases, sourceSchema: .unversionedUserDefaults, deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        ))
        XCTAssertThrowsError(try M12Settings.migrateOwnerState(
            [], sourceSchema: .version(2), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        ))
        XCTAssertThrowsError(try M12Settings.migrateOwnerState(
            [], sourceSchema: .version(1), deviceScope: fixture.globalScope.identity,
            operatingSystemVersion: os
        ))
        XCTAssertThrowsError(try M12OperatingSystemVersion(major: 0))
        XCTAssertThrowsError(try M12OperatingSystemVersion(major: 15, minor: -1))
    }

    func testMigrationEnforcesExistingEntryAndKeyLengthBoundaries() throws {
        let fixture = try M12SettingsFixture()
        let os = try M12OperatingSystemVersion(major: 15)
        let maximumCountEntries = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M12LegacySettingEntry(key: "legacy-\(index)", value: SettingValue(boolean: index.isMultiple(of: 2)))
        }
        let accepted = try M12Settings.migrateOwnerState(
            maximumCountEntries, sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        )
        XCTAssertEqual(accepted.unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)

        let tooManyEntries = maximumCountEntries + [
            try M12LegacySettingEntry(key: "legacy-overflow", value: SettingValue(boolean: true))
        ]
        XCTAssertThrowsError(try M12Settings.migrateOwnerState(
            tooManyEntries, sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        ))

        let maximumKey = String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes)
        let maximumKeyEntry = try M12LegacySettingEntry(key: maximumKey, value: SettingValue(boolean: true))
        XCTAssertEqual(try M12Settings.migrateOwnerState(
            [maximumKeyEntry], sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        ).unconsumedLegacyEntries.first?.key, maximumKey)
        XCTAssertThrowsError(try M12LegacySettingEntry(
            key: String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes + 1),
            value: SettingValue(boolean: true)
        ))
    }

    func testMigrationEnforcesTheSharedAggregateCompatibilityByteBudget() throws {
        let fixture = try M12SettingsFixture()
        let os = try M12OperatingSystemVersion(major: 15)
        let keys = (0..<16).map { "legacy-\($0)" }

        func entries(totalRetainedBytes: Int) throws -> [M12LegacySettingEntry] {
            var remainingValueBytes = totalRetainedBytes - keys.reduce(0) { $0 + $1.utf8.count }
            return try keys.map { key in
                let valueBytes = min(SettingValue.maximumStringBytes, remainingValueBytes)
                remainingValueBytes -= valueBytes
                return try M12LegacySettingEntry(
                    key: key,
                    value: SettingValue(string: String(repeating: "x", count: valueBytes))
                )
            }
        }

        let atLimit = try entries(totalRetainedBytes: ConfigSnapshot.maximumCompatibilityBytes)
        let accepted = try M12Settings.migrateOwnerState(
            atLimit, sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        )
        let retainedBytes = accepted.unconsumedLegacyEntries.reduce(0) {
            $0 + $1.key.utf8.count + $1.value.boundedUTF8ByteCount
        }
        XCTAssertEqual(retainedBytes, ConfigSnapshot.maximumCompatibilityBytes)

        let overLimit = try entries(totalRetainedBytes: ConfigSnapshot.maximumCompatibilityBytes + 1)
        XCTAssertThrowsError(try M12Settings.migrateOwnerState(
            overLimit, sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        ))
    }

    func testLegacyValuesEnforceTheirExistingIndividualStringBound() throws {
        let fixture = try M12SettingsFixture()
        let os = try M12OperatingSystemVersion(major: 15)
        let maximumValue = try SettingValue(string: String(repeating: "v", count: SettingValue.maximumStringBytes))
        let migrated = try M12Settings.migrateOwnerState(
            [try M12LegacySettingEntry(key: "legacy-value", value: maximumValue)],
            sourceSchema: .version(1), deviceScope: fixture.deviceIdentity,
            operatingSystemVersion: os
        )
        XCTAssertEqual(migrated.unconsumedLegacyEntries.first?.value, maximumValue)
        XCTAssertThrowsError(try SettingValue(
            string: String(repeating: "v", count: SettingValue.maximumStringBytes + 1)
        ))
    }

    func testUnknownOwnerStateRemainsInertAndDescriptionsRedactValues() throws {
        let fixture = try M12SettingsFixture()
        let operatingSystemVersion = try M12OperatingSystemVersion(major: 15, minor: 0, patch: 1)
        let privateValue = try M12LegacySettingEntry(
            key: "unknownPrivateKey",
            value: SettingValue(string: "sensitive-fixture-value")
        )
        let otherValue = try M12LegacySettingEntry(
            key: "alpha-private-key", value: SettingValue(string: "another-sensitive-fixture")
        )
        let input = [privateValue, otherValue]
        let migration = try M12Settings.migrateOwnerState(
            input, sourceSchema: .version(M12DeviceOwnerState.currentSchemaVersion),
            deviceScope: fixture.deviceIdentity, operatingSystemVersion: operatingSystemVersion
        )
        let replay = try M12Settings.migrateOwnerState(
            input, sourceSchema: .version(M12DeviceOwnerState.currentSchemaVersion),
            deviceScope: fixture.deviceIdentity, operatingSystemVersion: operatingSystemVersion
        )

        XCTAssertEqual(migration.unconsumedLegacyEntries, [otherValue, privateValue])
        XCTAssertEqual(migration.unconsumedLegacyKeys, ["alpha-private-key", "unknownPrivateKey"])
        XCTAssertEqual(migration.schemaVersion, M12DeviceOwnerState.currentSchemaVersion)
        XCTAssertEqual(migration.deviceState.scope, fixture.deviceIdentity)
        XCTAssertEqual(migration.deviceState.operatingSystemVersion, operatingSystemVersion)
        XCTAssertEqual(migration.reconstructedDerivedSettingIDs.map(\.rawValue), ["SET-074"])
        XCTAssertEqual(replay, migration, "The same versioned device-scope input must replay deterministically.")
        for text in [
            String(describing: privateValue), String(reflecting: privateValue),
            String(describing: migration), String(reflecting: migration)
        ] {
            XCTAssertFalse(text.contains("unknownPrivateKey"))
            XCTAssertFalse(text.contains("sensitive-fixture-value"))
            XCTAssertFalse(text.contains("alpha-private-key"))
            XCTAssertFalse(text.contains("another-sensitive-fixture"))
        }

        XCTAssertThrowsError(try M12Settings.migrateOwnerState(
            input, sourceSchema: .version(M12DeviceOwnerState.currentSchemaVersion + 1),
            deviceScope: fixture.deviceIdentity, operatingSystemVersion: operatingSystemVersion
        )) { error in
            let diagnostic = String(describing: error) + String(reflecting: error)
            XCTAssertFalse(diagnostic.contains("unknownPrivateKey"))
            XCTAssertFalse(diagnostic.contains("sensitive-fixture-value"))
            XCTAssertFalse(diagnostic.contains("alpha-private-key"))
            XCTAssertFalse(diagnostic.contains("another-sensitive-fixture"))
        }

        requireM12Sendable(M12OperatingSystemVersion.self)
        requireM12Sendable(M12OwnerStateSettingDescriptor.self)
        requireM12Sendable(M12DeviceOwnerState.self)
        requireM12Sendable(M12LegacySettingEntry.self)
        requireM12Sendable(M12OwnerStateMigration.self)
        requireM12Sendable(M12BackupConfiguration.self)
    }
}

private struct M12SettingsFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let installationID = Self.uuid(1)
    let deviceID = Self.uuid(2)
    let globalScope: SettingScope
    let deviceScope: SettingScope
    let deviceIdentity: Scope

    init() throws {
        globalScope = try SettingScope(installationID: InstallationID(rawValue: installationID))
        deviceScope = try SettingScope(
            installationID: InstallationID(rawValue: installationID),
            deviceID: DeviceID(rawValue: deviceID)
        )
        deviceIdentity = try Scope(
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

    func setting(_ value: SettingValue, owner: ConfigurationModule = .dataTransfer) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(M12Settings.skipNonCopyableBackupFilesSettingID), scope: globalScope),
            value: value,
            businessOwner: owner
        )
    }

    func context(for snapshot: ConfigSnapshot) throws -> FrozenContext {
        try context(scope: snapshot.scope, revision: snapshot.revision)
    }

    func context(scope: SettingScope, revision: ConfigurationRevision) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
    }

    func candidate(against snapshot: ConfigSnapshot, entries: [SettingCandidateEntry]) throws -> ConfigurationCandidate {
        try ConfigurationCandidate(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: context(for: snapshot),
            entries: entries
        )
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private actor M12ValidationGate {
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

private func requireM12Sendable<T: Sendable>(_ type: T.Type) {}
