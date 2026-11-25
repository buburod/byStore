import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0016Tests: XCTestCase {
    func testFourGlobalDescriptorsMatchM02OwnershipDefaultsAndEffects() throws {
        let contracts = try M07Settings.globalSettingContracts()
        XCTAssertEqual(contracts.map { $0.descriptor.id.rawValue }, ["SET-041", "SET-043", "SET-045", "SET-050"])
        let expected: [(String, String, Bool)] = [
            ("SET-041", "customizeEntitlements", false),
            ("SET-043", "customizeAppId", false),
            ("SET-045", "customizeProvisioningProfile", false),
            ("SET-050", "autoFixAppGroupIDs", true)
        ]
        for (contract, (id, alias, defaultValue)) in zip(contracts, expected) {
            let descriptor = contract.descriptor
            XCTAssertEqual(descriptor.aliases, [alias], id)
            XCTAssertEqual(descriptor.valueKind, .boolean, id)
            XCTAssertEqual(descriptor.upstreamDefault, .value(SettingValue(boolean: defaultValue)), id)
            XCTAssertEqual(descriptor.acceptedOverride, .absent, id)
            XCTAssertTrue(descriptor.materializeDefaultInSnapshot, id)
            XCTAssertEqual(descriptor.businessOwner, .provisioning, id)
            XCTAssertEqual(descriptor.writer, .configuration, id)
            XCTAssertEqual(descriptor.scopes, [.global], id)
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping, id)
            XCTAssertEqual(descriptor.definition.effect, .nextOperation, id)
            XCTAssertEqual(descriptor.definition.transition, .none, id)
            XCTAssertTrue(descriptor.isSensitive, id)
            XCTAssertEqual(contract.storage, .protectedCFGv1JSON, id)
            XCTAssertEqual(contract.privacy, .privateMetadata, id)
            XCTAssertEqual(contract.authorizedConsumer, .provisioning, id)
            XCTAssertEqual(contract.migration, .cfgV1ExactAliasAndType, id)
        }
        XCTAssertEqual(try M07Settings.configurationRegistry().descriptors.count, 4)
        let appDescriptors = try M07Settings.applicationSettingContracts()
        XCTAssertEqual(appDescriptors.map { $0.id.rawValue }, ["SET-110", "SET-125", "SET-126", "SET-128", "SET-129"])
        XCTAssertTrue(appDescriptors.allSatisfy {
            $0.businessOwner == .provisioning && $0.writer == .provisioning
                && $0.scope == .application && $0.transition == .none
        })
        XCTAssertNil(try M07Settings.configurationRegistry().descriptor(for: SettingID("SET-110")))
        XCTAssertNil(try M07Settings.configurationRegistry().descriptor(for: SettingID("SET-125")))
        XCTAssertNil(try M07Settings.configurationRegistry().descriptor(for: SettingID("SET-126")))
        XCTAssertNil(try M07Settings.configurationRegistry().descriptor(for: SettingID("SET-128")))
        XCTAssertNil(try M07Settings.configurationRegistry().descriptor(for: SettingID("SET-129")))
    }

    func testGlobalProjectionUsesDefaultsAndFreezesExplicitRequestsAtOneRevision() throws {
        let fixture = try M07Fixture()
        let defaults = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 5),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 5)
        )
        XCTAssertFalse(defaults.requestedEntitlementCustomization)
        XCTAssertFalse(defaults.requestedCustomBundleIdentifier)
        XCTAssertFalse(defaults.requestedCustomProvisioningProfile)
        XCTAssertTrue(defaults.requestedAppGroupIDAutoFix)

        let explicit = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 6, settings: [
                fixture.setting("SET-041", SettingValue(boolean: true)),
                fixture.setting("SET-043", SettingValue(boolean: true)),
                fixture.setting("SET-045", SettingValue(boolean: true)),
                fixture.setting("SET-050", SettingValue(boolean: false))
            ]),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 6)
        )
        XCTAssertTrue(explicit.requestedEntitlementCustomization)
        XCTAssertTrue(explicit.requestedCustomBundleIdentifier)
        XCTAssertTrue(explicit.requestedCustomProvisioningProfile)
        XCTAssertFalse(explicit.requestedAppGroupIDAutoFix)
        XCTAssertEqual(explicit.revision.rawValue, 6)
        XCTAssertEqual(explicit.snapshotID.scope, fixture.globalScope.identity)
        XCTAssertEqual(explicit.schemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(explicit.description, "M07GlobalConfiguration(<redacted>)")
        XCTAssertEqual(String(reflecting: explicit), "M07GlobalConfiguration(<redacted>)")
    }

    func testGlobalDescriptorRejectsWrongTypeScopeOwnerAndStaleSnapshot() throws {
        let fixture = try M07Fixture()
        let descriptor = try XCTUnwrap(
            M07Settings.configurationRegistry().descriptor(for: SettingID("SET-041"))
        )
        XCTAssertNil(descriptor.definition.accepts(SettingChange(
            identity: SettingIdentity(id: descriptor.id, scope: fixture.globalScope),
            action: .set(SettingValue(boolean: true))
        )))
        XCTAssertEqual(descriptor.definition.accepts(SettingChange(
            identity: SettingIdentity(id: descriptor.id, scope: fixture.deviceScope),
            action: .set(SettingValue(boolean: true))
        )), .wrongScope)
        XCTAssertEqual(descriptor.definition.accepts(SettingChange(
            identity: SettingIdentity(id: descriptor.id, scope: fixture.globalScope),
            action: .set(SettingValue(integer: 1))
        )), .wrongValueType)

        let wrongOwner = try fixture.setting("SET-041", SettingValue(boolean: true), owner: .accounts)
        assertFailure(.invalidInput) {
            _ = try M07GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7, settings: [wrongOwner]),
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 7)
            )
        }
        assertFailure(.staleGeneration) {
            _ = try M07GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7),
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 8)
            )
        }
        assertFailure(.staleGeneration) {
            _ = try M07GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7),
                expectedScope: fixture.otherGlobalScope,
                expectedRevision: ConfigurationRevision(rawValue: 7)
            )
        }
        assertFailure(.staleGeneration) {
            _ = try M07GlobalConfiguration(
                snapshot: fixture.snapshot(revision: 7, schemaVersion: 99),
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 7)
            )
        }
    }

    func testGlobalMigrationIsDeterministicExactTypedAndPreservesUnknownEntries() throws {
        let fixture = try M07Fixture()
        let entries = [
            try M07LegacySettingEntry(key: "customizeEntitlements", value: SettingValue(boolean: true), sourceScopeProvenance: fixture.globalScope),
            try M07LegacySettingEntry(key: "customizeAppId", value: SettingValue(boolean: false), sourceScopeProvenance: fixture.globalScope),
            try M07LegacySettingEntry(key: "customizeProvisioningProfile", value: SettingValue(boolean: true), sourceScopeProvenance: fixture.globalScope),
            try M07LegacySettingEntry(key: "autoFixAppGroupIDs", value: SettingValue(boolean: false), sourceScopeProvenance: fixture.globalScope),
            try M07LegacySettingEntry(key: "opaque.private.key", value: SettingValue(string: "PRIVATE-M07-UNKNOWN"), sourceScopeProvenance: fixture.globalScope)
        ]
        let original = try M07Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: entries
        )
        let reversed = try M07Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: entries.reversed()
        )
        let shuffled = try M07Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope,
            entries: [entries[3], entries[1], entries[4], entries[0], entries[2]]
        )
        XCTAssertEqual(original, reversed)
        XCTAssertEqual(original, shuffled)
        XCTAssertEqual(original.settings.map { $0.identity.id.rawValue }, ["SET-041", "SET-043", "SET-045", "SET-050"])
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.key), ["opaque.private.key"])
        XCTAssertEqual(original.settings.map(\.value.booleanValue), [true, false, true, false])
        XCTAssertFalse(original.description.contains("PRIVATE-M07-UNKNOWN"))

        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(2), targetScope: fixture.globalScope, entries: entries
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(SettingSchema.v1Version), targetScope: fixture.globalScope,
                entries: [entries[0], entries[0]]
            )
        }
        // The migration contract accepts the exact historical alias only. A canonical
        // SET identifier in the legacy namespace remains opaque and cannot override it.
        let canonicalIdentifierEntry = try M07LegacySettingEntry(
            key: M07Settings.set041, value: SettingValue(boolean: false), sourceScopeProvenance: fixture.globalScope
        )
        let independentRepresentations = try M07Settings.migrateConfiguration(
            sourceSchema: .version(SettingSchema.v1Version), targetScope: fixture.globalScope,
            entries: [entries[0], canonicalIdentifierEntry]
        )
        XCTAssertEqual(independentRepresentations.settings.first?.value, SettingValue(boolean: true))
        XCTAssertEqual(independentRepresentations.unconsumedLegacyEntries.map(\.key), ["SET-041"])
        let wrongType = try M07LegacySettingEntry(
            key: M07Settings.customizeEntitlementsLegacyAlias,
            value: SettingValue(string: "true"),
            sourceScopeProvenance: fixture.globalScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(SettingSchema.v1Version), targetScope: fixture.globalScope,
                entries: [wrongType]
            )
        }
        let stale = try M07LegacySettingEntry(
            key: M07Settings.customizeEntitlementsLegacyAlias,
            value: SettingValue(boolean: true),
            sourceScopeProvenance: fixture.otherGlobalScope
        )
        assertFailure(.staleGeneration) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(SettingSchema.v1Version), targetScope: fixture.globalScope, entries: [stale]
            )
        }
        let defaultsOnly = try M07Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: []
        )
        XCTAssertTrue(defaultsOnly.settings.isEmpty)
    }

    func testGlobalProjectionReadsThroughM02PortAndHonorsCancellationBoundaries() async throws {
        let fixture = try M07Fixture()
        let snapshot = try fixture.snapshot(revision: 11)
        let port = M07ConfigurationPortStub(snapshot: snapshot)
        let projected = try await M07Settings.loadGlobalConfiguration(
            from: port,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 11)
        )
        XCTAssertTrue(projected.requestedAppGroupIDAutoFix)
        let successfulReads = await port.readCount()
        XCTAssertEqual(successfulReads, 1)

        let startGate = M07TaskStartGate()
        let preReadPort = M07ConfigurationPortStub(snapshot: snapshot)
        let preReadTask = Task {
            await startGate.wait()
            return try await M07Settings.loadGlobalConfiguration(
                from: preReadPort,
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 11)
            )
        }
        await startGate.waitUntilRegistered()
        preReadTask.cancel()
        await startGate.release()
        do {
            _ = try await preReadTask.value
            XCTFail("Pre-read cancellation must reject the projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .cancelled)
        }
        let preReadCount = await preReadPort.readCount()
        XCTAssertEqual(preReadCount, 0)

        let gatePort = M07SnapshotGatePort(snapshot: snapshot)
        let task = Task {
            try await M07Settings.loadGlobalConfiguration(
                from: gatePort,
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 11)
            )
        }
        await gatePort.waitUntilSnapshotIsRequested()
        task.cancel()
        await gatePort.releaseSnapshot()
        do {
            _ = try await task.value
            XCTFail("Post-read cancellation must prevent delivery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .cancelled)
        }
        let postReadCount = await gatePort.readCount()
        let postReadMutations = await gatePort.mutationCount()
        XCTAssertEqual(postReadCount, 1)
        XCTAssertEqual(postReadMutations, 0)
    }

    func testApplicationContractsKeepOwnerStateOutOfM02AndPreserveDefaults() throws {
        let contracts = try M07Settings.applicationSettingContracts()
        let byID = Dictionary(uniqueKeysWithValues: contracts.map { ($0.id.rawValue, $0) })
        XCTAssertEqual(byID["SET-110"]?.kind, .profileAssignments)
        XCTAssertEqual(byID["SET-110"]?.defaultValue, .emptyMap)
        XCTAssertEqual(byID["SET-110"]?.storage, .ownerDatabase)
        XCTAssertEqual(byID["SET-110"]?.migration, .ownerV1RevalidateOrReconstruct)
        XCTAssertEqual(byID["SET-110"]?.effect, .ownerManaged)
        XCTAssertEqual(byID["SET-125"]?.kind, .optionalBundleIdentifier)
        XCTAssertEqual(byID["SET-125"]?.defaultValue, .absent)
        XCTAssertEqual(byID["SET-126"]?.defaultValue, .falseValue)
        XCTAssertEqual(byID["SET-126"]?.legacyAliases, ["useMainProfile"])
        XCTAssertEqual(byID["SET-128"]?.storage, .ownerDatabaseAndProtectedFiles)
        XCTAssertEqual(byID["SET-129"]?.storage, .ownerDatabaseAndProtectedFiles)
        XCTAssertEqual(byID["SET-128"]?.legacyAliases, [])
        XCTAssertEqual(byID["SET-129"]?.legacyAliases, [])
        XCTAssertEqual(byID["SET-128"]?.effect, .nextOperation)
        XCTAssertEqual(byID["SET-129"]?.effect, .nextOperation)
        XCTAssertTrue(try M07Settings.configurationRegistry().descriptors.allSatisfy { $0.writer == .configuration })
        XCTAssertTrue(contracts.allSatisfy { $0.writer == .provisioning })
    }

    func testApplicationOwnerValuesPreserveAbsentAndEmptyAndValidateCollectionBounds() throws {
        let fixture = try M07Fixture()
        let absent = try M07ApplicationConfiguration(scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 1))
        XCTAssertTrue(absent.assignedProfileHints.isEmpty)
        XCTAssertNil(absent.customBundleIdentifier)
        XCTAssertFalse(absent.requestsMainProfileReuse)
        XCTAssertNil(absent.entitlementOverrides)
        XCTAssertNil(absent.protectedProfileOverrides)

        let explicitEmpty = try M07ApplicationConfiguration(
            scope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 2),
            entitlementOverrides: [],
            protectedProfileOverrides: []
        )
        XCTAssertEqual(explicitEmpty.entitlementOverrides, [])
        XCTAssertEqual(explicitEmpty.protectedProfileOverrides, [])
        XCTAssertNotEqual(absent, explicitEmpty)

        let profileHint = try M07ProfileAssignment(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"),
            profileUUID: M07Fixture.uuid(21)
        )
        let withHint = try M07ApplicationConfiguration(
            scope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 3),
            assignedProfileHints: [profileHint],
            customBundleIdentifier: EffectiveBundleID(rawValue: "com.example.custom")
        )
        XCTAssertEqual(withHint.profileHint(for: EffectiveBundleID(rawValue: "com.example.app")), profileHint.profileUUID)
        XCTAssertEqual(withHint.description, "M07ApplicationConfiguration(<redacted>)")
        XCTAssertFalse(String(reflecting: withHint).contains("com.example"))

        let invalidScope = fixture.deviceScope
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(scope: invalidScope, revision: ConfigurationRevision(rawValue: 1))
        }
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1),
                customBundleIdentifier: EffectiveBundleID(rawValue: "not a bundle id")
            )
        }
        let duplicateHint = try M07ProfileAssignment(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"),
            profileUUID: M07Fixture.uuid(22)
        )
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1),
                assignedProfileHints: [profileHint, duplicateHint]
            )
        }
        XCTAssertNoThrow(try M07Settings.validateExtensionBundleIdentifier(
            EffectiveBundleID(rawValue: "com.example.app.share"),
            parent: EffectiveBundleID(rawValue: "com.example.app")
        ))
        assertFailure(.invalidInput) {
            try M07Settings.validateExtensionBundleIdentifier(
                EffectiveBundleID(rawValue: "com.other.app.share"),
                parent: EffectiveBundleID(rawValue: "com.example.app")
            )
        }
    }

    func testOwnerV1MigrationRevalidatesProvenanceAndPreservesUnknownEntries() throws {
        let fixture = try M07Fixture()
        let assignment = try M07ProfileAssignment(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"),
            profileUUID: M07Fixture.uuid(31)
        )
        let known = try M07LegacyApplicationSettingEntry(
            key: M07Settings.assignedAppProvisioningProfilesLegacyAlias,
            value: .profileAssignments([assignment]),
            sourceScopeProvenance: fixture.appScope
        )
        let unknown = try M07LegacyApplicationSettingEntry(
            key: "future.private.setting",
            value: .opaque(try SettingValue(string: "PRIVATE-OWNER-HINT")),
            sourceScopeProvenance: fixture.appScope
        )
        let result = try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1),
            targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 8),
            entries: [known, unknown]
        )
        XCTAssertEqual(result.assignedProfileHints, [assignment])
        XCTAssertEqual(result.scope, fixture.appScope)
        XCTAssertEqual(result.revision.rawValue, 8)
        XCTAssertEqual(result.unconsumedLegacyEntries, [unknown])
        XCTAssertFalse(result.debugDescription.contains("PRIVATE-OWNER-HINT"))

        let reversed = try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 8), entries: [unknown, known]
        )
        XCTAssertEqual(result, reversed)
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 8), entries: [known]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(2), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 8), entries: [known]
            )
        }
        let missingProvenance = try M07LegacyApplicationSettingEntry(
            key: M07Settings.assignedAppProvisioningProfilesLegacyAlias,
            value: .profileAssignments([assignment]), sourceScopeProvenance: nil
        )
        assertFailure(.staleGeneration) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 8), entries: [missingProvenance]
            )
        }
        let otherScope = try fixture.otherAppScope()
        let crossApp = try M07LegacyApplicationSettingEntry(
            key: M07Settings.assignedAppProvisioningProfilesLegacyAlias,
            value: .profileAssignments([assignment]), sourceScopeProvenance: otherScope
        )
        assertFailure(.staleGeneration) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 8), entries: [crossApp]
            )
        }
        let wrongType = try M07LegacyApplicationSettingEntry(
            key: M07Settings.assignedAppProvisioningProfilesLegacyAlias,
            value: .boolean(true), sourceScopeProvenance: fixture.appScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 8), entries: [wrongType]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 8), entries: [known, known]
            )
        }
    }

    func testUnknownMigrationEntriesMustUseBoundedOpaqueRepresentation() throws {
        let fixture = try M07Fixture()
        let entitlementPayload = try ProvisioningEntitlements(entries: (0..<15).map { index in
            try ProvisioningEntitlement(
                key: "k\(index)",
                value: .string(String(repeating: "x", count: 4_000))
            )
        })
        let override = try M07EntitlementOverride(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"),
            requestedEntitlements: entitlementPayload
        )
        let unknownTyped = try M07LegacyApplicationSettingEntry(
            key: "future.typed.payload",
            value: .entitlementOverrides([override]),
            sourceScopeProvenance: fixture.appScope
        )

        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1), entries: [unknownTyped]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1), entries: [unknownTyped]
            )
        }
    }

    func testCFGv1ApplicationMigrationPreservesUnknownValuesAndRejectsConflicts() throws {
        let fixture = try M07Fixture()
        let entries = [
            try M07LegacyApplicationSettingEntry(
                key: M07Settings.customBundleIdentifierLegacyAlias,
                value: .optionalBundleIdentifier("com.example.rebranded"), sourceScopeProvenance: fixture.appScope
            ),
            try M07LegacyApplicationSettingEntry(
                key: M07Settings.useMainProfileLegacyAlias,
                value: .boolean(false), sourceScopeProvenance: fixture.appScope
            ),
            try M07LegacyApplicationSettingEntry(
                key: "customEntitlementsByBundleID",
                value: .opaque(try SettingValue(string: "PRIVATE-OPAQUE")), sourceScopeProvenance: fixture.appScope
            )
        ]
        let result = try M07Settings.migrateApplicationConfiguration(
            sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 9), entries: entries
        )
        XCTAssertEqual(result.configuration.customBundleIdentifier?.rawValue, "com.example.rebranded")
        XCTAssertFalse(result.configuration.requestsMainProfileReuse)
        XCTAssertNil(result.configuration.entitlementOverrides)
        XCTAssertEqual(result.unconsumedLegacyEntries.map(\.key), ["customEntitlementsByBundleID"])
        XCTAssertFalse(result.description.contains("PRIVATE-OPAQUE"))
        XCTAssertFalse(result.debugDescription.contains("PRIVATE-OPAQUE"))
        XCTAssertEqual(result, try M07Settings.migrateApplicationConfiguration(
            sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 9), entries: entries.reversed()
        ))

        let typedConflict = try M07LegacyApplicationSettingEntry(
            key: "SET-125", value: .optionalBundleIdentifier("com.example.second"),
            sourceScopeProvenance: fixture.appScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 9), entries: [entries[0], typedConflict]
            )
        }
        let duplicateAlias = try M07LegacyApplicationSettingEntry(
            key: M07Settings.customBundleIdentifierLegacyAlias,
            value: .optionalBundleIdentifier("com.example.other"), sourceScopeProvenance: fixture.appScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 9), entries: [entries[0], duplicateAlias]
            )
        }
        let wrongType = try M07LegacyApplicationSettingEntry(
            key: M07Settings.useMainProfileLegacyAlias, value: .optionalBundleIdentifier(nil),
            sourceScopeProvenance: fixture.appScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 9), entries: [wrongType]
            )
        }
        let missingProvenance = try M07LegacyApplicationSettingEntry(
            key: M07Settings.customBundleIdentifierLegacyAlias,
            value: .optionalBundleIdentifier("com.example.rebranded"), sourceScopeProvenance: nil
        )
        assertFailure(.staleGeneration) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 9), entries: [missingProvenance]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 9), entries: [entries[0]]
            )
        }
    }

    func testMainProfileReuseIsOnlyMigratedWithCompleteSameProfileEvidence() throws {
        let fixture = try M07Fixture()
        let targets = try fixture.bundleTargets()
        let profileID = try fixture.profileID(40)
        let planRevision = try fixture.profilePlanDigest(41)
        let validation = try ProfileValidation(
            planRevision: planRevision,
            profileSetRevision: 4,
            evaluatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            outcome: .authorized,
            targets: targets.map { try TargetProfileValidation(targetPath: $0.path, profileID: profileID, issues: []) }
        )
        let evidence = try M07MainProfileCompatibilityEvidence.evaluate(
            expectedApplicationScope: fixture.appScope,
            expectedPlanRevision: planRevision,
            expectedTargets: targets,
            validation: validation
        )
        let trueEntry = try M07LegacyApplicationSettingEntry(
            key: M07Settings.useMainProfileLegacyAlias, value: .boolean(true), sourceScopeProvenance: fixture.appScope
        )
        assertFailure(.unavailable) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry]
            )
        }
        let accepted = try M07Settings.migrateApplicationConfiguration(
            sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry],
            expectedPlanRevision: planRevision,
            expectedTargetPaths: targets.map(\.path),
            expectedProfileSetRevision: 4,
            mainProfileCompatibility: evidence
        )
        XCTAssertTrue(accepted.configuration.requestsMainProfileReuse)
        let reordered = try M07Settings.migrateApplicationConfiguration(
            sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry],
            expectedPlanRevision: planRevision,
            expectedTargetPaths: targets.map(\.path).reversed(),
            expectedProfileSetRevision: 4,
            mainProfileCompatibility: evidence
        )
        XCTAssertEqual(reordered, accepted)
        assertFailure(.unavailable) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry],
                expectedPlanRevision: planRevision,
                expectedTargetPaths: targets.map(\.path),
                mainProfileCompatibility: evidence
            )
        }

        let mismatchedProfiles = try ProfileValidation(
            planRevision: planRevision,
            profileSetRevision: 5,
            evaluatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            outcome: .authorized,
            targets: [
                try TargetProfileValidation(targetPath: targets[0].path, profileID: profileID, issues: []),
                try TargetProfileValidation(targetPath: targets[1].path, profileID: fixture.profileID(42), issues: [])
            ]
        )
        assertFailure(.unavailable) {
            _ = try M07MainProfileCompatibilityEvidence.evaluate(
                expectedApplicationScope: fixture.appScope,
                expectedPlanRevision: planRevision,
                expectedTargets: targets,
                validation: mismatchedProfiles
            )
        }
        assertFailure(.unavailable) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry],
                expectedPlanRevision: fixture.profilePlanDigest(43),
                expectedTargetPaths: targets.map(\.path),
                expectedProfileSetRevision: 4,
                mainProfileCompatibility: evidence
            )
        }

        // The profile/plan evidence must not be reusable for another installation merely
        // because the target paths and plan digest happen to match.
        let otherInstallationScope = try fixture.otherAppScope()
        let otherInstallationEntry = try M07LegacyApplicationSettingEntry(
            key: M07Settings.useMainProfileLegacyAlias,
            value: .boolean(true),
            sourceScopeProvenance: otherInstallationScope
        )
        assertFailure(.staleGeneration) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: otherInstallationScope,
                revision: ConfigurationRevision(rawValue: 3), entries: [otherInstallationEntry],
                expectedPlanRevision: planRevision,
                expectedTargetPaths: targets.map(\.path),
                expectedProfileSetRevision: 4,
                mainProfileCompatibility: evidence
            )
        }
        let differentAppSameInstallation = try fixture.sameInstallationOtherAppScope()
        let differentAppEntry = try M07LegacyApplicationSettingEntry(
            key: M07Settings.useMainProfileLegacyAlias,
            value: .boolean(true),
            sourceScopeProvenance: differentAppSameInstallation
        )
        assertFailure(.staleGeneration) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: differentAppSameInstallation,
                revision: ConfigurationRevision(rawValue: 3), entries: [differentAppEntry],
                expectedPlanRevision: planRevision,
                expectedTargetPaths: targets.map(\.path),
                expectedProfileSetRevision: 4,
                mainProfileCompatibility: evidence
            )
        }
        assertFailure(.staleGeneration) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry],
                expectedPlanRevision: planRevision,
                expectedTargetPaths: targets.map(\.path),
                expectedProfileSetRevision: 5,
                mainProfileCompatibility: evidence
            )
        }
        assertFailure(.unavailable) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry],
                expectedPlanRevision: planRevision,
                expectedTargetPaths: [targets[0].path, targets[0].path],
                expectedProfileSetRevision: 4,
                mainProfileCompatibility: evidence
            )
        }
        assertFailure(.unavailable) {
            _ = try M07Settings.migrateApplicationConfiguration(
                sourceSchema: .configurationV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2), entries: [trueEntry],
                expectedPlanRevision: planRevision,
                expectedTargetPaths: [targets[0].path],
                expectedProfileSetRevision: 4,
                mainProfileCompatibility: evidence
            )
        }
    }

    func testApplicationConfigurationRejectsAggregateEntitlementPayloadOverOneMiB() throws {
        let fixture = try M07Fixture()
        let overrides = try (0..<ProvisionRequest.maximumTargets).map { targetIndex in
            let entries = try (0..<4).map { entryIndex in
                try ProvisioningEntitlement(
                    key: "k\(entryIndex)",
                    value: .string(String(repeating: "x", count: 4_096))
                )
            }
            return try M07EntitlementOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.t\(targetIndex)"),
                requestedEntitlements: ProvisioningEntitlements(entries: entries)
            )
        }

        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1),
                entitlementOverrides: overrides
            )
        }
    }

    func testApplicationConfigurationRejectsExcessiveAggregateEntitlementStructure() throws {
        let fixture = try M07Fixture()
        func overrides(valueCounts: [Int]) throws -> [M07EntitlementOverride] {
            try (0..<50).map { targetIndex in
                let entries = try (0..<40).map { entryIndex in
                    let valueCount = valueCounts[targetIndex * 40 + entryIndex]
                    let repeatedValues = Array(repeating: "x", count: valueCount)
                    return try ProvisioningEntitlement(
                        key: "k\(entryIndex)", value: .strings(repeatedValues)
                    )
                }
                return try M07EntitlementOverride(
                    bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.s\(targetIndex)"),
                    requestedEntitlements: ProvisioningEntitlements(entries: entries)
                )
            }
        }

        var exactCounts = Array(repeating: 246, count: 2_000)
        for index in 0..<1_899 {
            exactCounts[index] = 247
        }
        let exactUsage = try M07ApplicationConfiguration.measureEntitlementOverrides(
            overrides(valueCounts: exactCounts), scope: fixture.appScope
        )
        XCTAssertEqual(exactUsage.structuralNodes, ArchivePolicy.maximumEntries)
        XCTAssertLessThanOrEqual(exactUsage.semanticBytes, M07Settings.maximumAggregateEntitlementBytes)

        var overCounts = exactCounts
        overCounts[1_899] += 1
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration.measureEntitlementOverrides(
                overrides(valueCounts: overCounts), scope: fixture.appScope
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1),
                entitlementOverrides: try overrides(valueCounts: overCounts)
            )
        }
    }

    func testProvisioningEntitlementsEnforcesEncodedPayloadLimitAndEntryBound() throws {
        let entries = try (0..<16).map { index in
            try ProvisioningEntitlement(
                key: "key_\(index)",
                value: .string(String(repeating: "x", count: index == 15 ? 4_000 : 4_096))
            )
        }
        // Semantic input remains below 65,536 bytes, but the encoded plist representation
        // includes collection/key overhead and exceeds the same contract ceiling.
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlements(entries: entries)
        }

        let tooManyEntries = try (0..<ProvisioningEntitlements.maximumEntries + 1).map { index in
            try ProvisioningEntitlement(key: "k\(index)", value: .boolean(false))
        }
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlements(entries: tooManyEntries)
        }

        let maximumEntries = try (0..<ProvisioningEntitlements.maximumEntries).map { index in
            try ProvisioningEntitlement(key: "entry_\(index)", value: .boolean(index.isMultiple(of: 2)))
        }
        XCTAssertEqual(try ProvisioningEntitlements(entries: maximumEntries).entries.count, ProvisioningEntitlements.maximumEntries)

        let maximumCollection = try ProvisioningEntitlements(entries: [
            ProvisioningEntitlement(key: "values", value: .strings(Array(repeating: "x", count: 256)))
        ])
        XCTAssertEqual(maximumCollection.entries.first?.value, .strings(Array(repeating: "x", count: 256)))
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlement(key: "values", value: .strings(Array(repeating: "x", count: 257)))
        }

        let maximumString = try ProvisioningEntitlements(entries: [
            ProvisioningEntitlement(key: "value", value: .string(String(repeating: "x", count: 4_096)))
        ])
        XCTAssertEqual(maximumString.entries.first?.value, .string(String(repeating: "x", count: 4_096)))
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlement(key: "value", value: .string(String(repeating: "x", count: 4_097)))
        }

        let maximumKey = String(repeating: "k", count: 255)
        XCTAssertEqual(try ProvisioningEntitlements(entries: [
            ProvisioningEntitlement(key: maximumKey, value: .boolean(true))
        ]).entries.first?.key, maximumKey)
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlement(key: maximumKey + "k", value: .boolean(true))
        }

        let multibyte = try ProvisioningEntitlements.measureResourceUsage(entries: [
            ProvisioningEntitlement(key: "e", value: .string("é🧪"))
        ])
        XCTAssertEqual(multibyte.semanticBytes, 1 + 2 + 4)

        XCTAssertEqual(try ProvisioningEntitlements(entries: []).entries, [])
        XCTAssertEqual(
            try ProvisioningEntitlements(entries: [
                ProvisioningEntitlement(key: "empty_array", value: .strings([]))
            ]).entries.first?.value,
            .strings([])
        )
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlement(key: "empty_string", value: .string(""))
        }
    }

    func testProvisioningEntitlementsEnforcesExactSemanticBoundary() throws {
        let keys = Array("abcdefghijklmnop")
        func entries(lastValueLength: Int) throws -> [ProvisioningEntitlement] {
            try (0..<16).map { index in
                try ProvisioningEntitlement(
                    key: String(keys[index]),
                    value: .string(String(repeating: "x", count: index == 15 ? lastValueLength : 4_096))
                )
            }
        }

        let exactEntries = try entries(lastValueLength: 4_080)
        let exactUsage = try ProvisioningEntitlements.measureResourceUsage(entries: exactEntries)
        XCTAssertEqual(exactUsage.semanticBytes, UInt64(ProvisioningEntitlements.maximumEncodedBytes))
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlements.measureResourceUsage(entries: entries(lastValueLength: 4_081))
        }
    }

    func testApplicationEntitlementOverrideCountDuplicatesAndOrderingAreBounded() throws {
        let fixture = try M07Fixture()
        func override(_ index: Int) throws -> M07EntitlementOverride {
            try M07EntitlementOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.t\(index)"),
                requestedEntitlements: ProvisioningEntitlements(entries: [
                    ProvisioningEntitlement(key: "enabled", value: .boolean(index.isMultiple(of: 2)))
                ])
            )
        }

        let maximum = try (0..<ProvisionRequest.maximumTargets).map { try override($0) }
        let accepted = try M07ApplicationConfiguration(
            scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 1), entitlementOverrides: maximum
        )
        XCTAssertEqual(accepted.entitlementOverrides?.count, ProvisionRequest.maximumTargets)
        XCTAssertEqual(accepted, try M07ApplicationConfiguration(
            scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 1), entitlementOverrides: maximum.reversed()
        ))

        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 1),
                entitlementOverrides: maximum + [try override(ProvisionRequest.maximumTargets)]
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 1),
                entitlementOverrides: [try override(0), try override(0)]
            )
        }
    }

    func testProvisioningEntitlementsAcceptsExactEncodedLimitAndRejectsNextByte() throws {
        func entries(lastValueLength: Int) throws -> [ProvisioningEntitlement] {
            try (0..<16).map { index in
                try ProvisioningEntitlement(
                    key: "key_\(index)",
                    value: .string(String(repeating: "x", count: index == 15 ? lastValueLength : 4_096))
                )
            }
        }

        var lower = 1
        var upper = 4_096
        var exactLength: Int?
        while lower <= upper {
            let candidate = lower + (upper - lower) / 2
            let usage = try ProvisioningEntitlements.measureResourceUsage(entries: entries(lastValueLength: candidate))
            if usage.encodedBytes == UInt64(ProvisioningEntitlements.maximumEncodedBytes) {
                exactLength = candidate
                break
            } else if usage.encodedBytes < UInt64(ProvisioningEntitlements.maximumEncodedBytes) {
                lower = candidate + 1
            } else {
                upper = candidate - 1
            }
        }
        let acceptedLength = try XCTUnwrap(exactLength, "The bounded ASCII dictionary must reach the exact encoded boundary.")
        let exactEntries = try entries(lastValueLength: acceptedLength)
        let exactUsage = try ProvisioningEntitlements.measureResourceUsage(entries: exactEntries)
        XCTAssertEqual(exactUsage.encodedBytes, UInt64(ProvisioningEntitlements.maximumEncodedBytes))
        let accepted = try ProvisioningEntitlements(entries: exactEntries)
        XCTAssertEqual(accepted.encodedByteCount, exactUsage.encodedBytes)
        XCTAssertEqual(accepted.semanticByteCount, exactUsage.semanticBytes)

        let oneByteOver = try entries(lastValueLength: acceptedLength + 1)
        let overUsage = try ProvisioningEntitlements.measureResourceUsage(entries: oneByteOver)
        XCTAssertEqual(overUsage.encodedBytes, UInt64(ProvisioningEntitlements.maximumEncodedBytes + 1))
        assertFailure(.invalidInput) {
            _ = try ProvisioningEntitlements(entries: oneByteOver)
        }
    }

    func testApplicationConfigurationAcceptsExactOneMiBPlistAndRejectsNextByte() throws {
        let fixture = try M07Fixture()
        func overrides(lastValueLength: Int) throws -> [M07EntitlementOverride] {
            try (0..<17).map { targetIndex in
                let entries = try (0..<15).map { entryIndex in
                    let length = targetIndex == 16 && entryIndex == 14 ? lastValueLength : 4_096
                    return try ProvisioningEntitlement(
                        key: "key_\(entryIndex)",
                        value: .string(String(repeating: "x", count: length))
                    )
                }
                return try M07EntitlementOverride(
                    bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.\(String(repeating: "b", count: 15))\(targetIndex)"),
                    requestedEntitlements: ProvisioningEntitlements(entries: entries)
                )
            }
        }

        let limit = M07Settings.maximumAggregateEntitlementBytes
        var lower = 1
        var upper = 4_096
        var exactLength: Int?
        while lower <= upper {
            let candidate = lower + (upper - lower) / 2
            let measured = try M07ApplicationConfiguration.measureEntitlementOverrides(
                overrides(lastValueLength: candidate), scope: fixture.appScope
            )
            if measured.serializedBytes == limit {
                exactLength = candidate
                break
            } else if measured.serializedBytes < limit {
                lower = candidate + 1
            } else {
                upper = candidate - 1
            }
        }
        let acceptedLength = try XCTUnwrap(exactLength, "The ASCII plist fixture must reach the exact byte boundary.")
        let exactOverrides = try overrides(lastValueLength: acceptedLength)
        let exactUsage = try M07ApplicationConfiguration.measureEntitlementOverrides(
            exactOverrides, scope: fixture.appScope
        )
        XCTAssertEqual(exactUsage.serializedBytes, limit)
        XCTAssertLessThanOrEqual(exactUsage.structuralNodes, ArchivePolicy.maximumEntries)
        XCTAssertLessThanOrEqual(exactUsage.semanticBytes, limit)
        XCTAssertEqual(try M07ApplicationConfiguration(
            scope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 4),
            entitlementOverrides: exactOverrides
        ).entitlementSemanticBytes, exactUsage.semanticBytes)

        let oneByteOver = try overrides(lastValueLength: acceptedLength + 1)
        let overUsage = try M07ApplicationConfiguration.measureEntitlementOverrides(
            oneByteOver, scope: fixture.appScope
        )
        XCTAssertEqual(overUsage.serializedBytes, limit + 1)
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 4),
                entitlementOverrides: oneByteOver
            )
        }
    }

    func testAggregateEntitlementSemanticAccountingRejectsOneByteOverLimit() throws {
        let fixture = try M07Fixture()
        func overrides(keyPadding: Int, extraKeyBytes: Int = 0) throws -> [M07EntitlementOverride] {
            try (0..<17).map { targetIndex in
                let entries = try (0..<15).map { entryIndex in
                    let padding = keyPadding + (targetIndex == 16 && entryIndex == 14 ? extraKeyBytes : 0)
                    return try ProvisioningEntitlement(
                        key: String(repeating: "k", count: 3 + padding) + "_\(entryIndex)",
                        value: .string(String(repeating: "x", count: 4_096))
                    )
                }
                let target = "com.example.app.s\(targetIndex)"
                return try M07EntitlementOverride(
                    bundleIdentifier: EffectiveBundleID(rawValue: target),
                    requestedEntitlements: ProvisioningEntitlements(entries: entries)
                )
            }
        }

        let limit = M07Settings.maximumAggregateEntitlementBytes
        var lower = 0
        var upper = 255
        var largestUniformPadding: Int?
        var largestUniformUsage: M07EntitlementResourceUsage?
        while lower <= upper {
            let candidate = lower + (upper - lower) / 2
            do {
                let usage = try M07ApplicationConfiguration.measureEntitlementOverrides(
                    overrides(keyPadding: candidate), scope: fixture.appScope
                )
                largestUniformPadding = candidate
                largestUniformUsage = usage
                lower = candidate + 1
            } catch {
                upper = candidate - 1
            }
        }
        let uniformPadding = try XCTUnwrap(largestUniformPadding)
        let uniformUsage = try XCTUnwrap(largestUniformUsage)
        XCTAssertLessThanOrEqual(uniformUsage.semanticBytes, limit)
        let remainingBytes = Int(limit - uniformUsage.semanticBytes)
        XCTAssertLessThan(remainingBytes, 255, "The bounded entitlement-key field must reach the exact semantic boundary.")

        let exact = try M07ApplicationConfiguration.measureEntitlementOverrides(
            overrides(keyPadding: uniformPadding, extraKeyBytes: remainingBytes), scope: fixture.appScope
        )
        XCTAssertEqual(exact.semanticBytes, limit)
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration.measureEntitlementOverrides(
                overrides(keyPadding: uniformPadding, extraKeyBytes: remainingBytes + 1), scope: fixture.appScope
            )
        }
    }

    func testProtectedProfileOverrideCountUsesProvisioningTargetBound() throws {
        let fixture = try M07Fixture()
        let exact = try (0..<ProvisionRequest.maximumTargets).map { index in
            try M07ProtectedProfileOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.p\(index)"),
                protectedProfile: fixture.artifact("mobileprovision", byteCount: 1)
            )
        }
        XCTAssertEqual(try M07ApplicationConfiguration(
            scope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 1),
            protectedProfileOverrides: exact
        ).protectedProfileOverrides?.count, ProvisionRequest.maximumTargets)

        let overLimit = try exact + [M07ProtectedProfileOverride(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.extra"),
            protectedProfile: fixture.artifact("mobileprovision", byteCount: 1)
        )]
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1),
                protectedProfileOverrides: overLimit
            )
        }
    }

    func testEntitlementAndProtectedProfileReferencesAreBoundedAndNotAuthority() throws {
        let fixture = try M07Fixture()
        let entitlements = try ProvisioningEntitlements(entries: [
            ProvisioningEntitlement(key: "application-identifier", value: .string("TEAM.com.example.app")),
            ProvisioningEntitlement(key: "get-task-allow", value: .boolean(false))
        ])
        let entitlementOverride = try M07EntitlementOverride(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"), requestedEntitlements: entitlements
        )
        let reference = try fixture.artifact("mobileprovision", byteCount: 1_024)
        let profileOverride = try M07ProtectedProfileOverride(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"), protectedProfile: reference
        )
        let application = try M07ApplicationConfiguration(
            scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 4),
            entitlementOverrides: [entitlementOverride], protectedProfileOverrides: [profileOverride]
        )
        XCTAssertEqual(application.entitlementOverrides, [entitlementOverride])
        XCTAssertEqual(application.protectedProfileOverrides, [profileOverride])
        XCTAssertGreaterThan(application.entitlementSemanticBytes, 0)
        XCTAssertEqual(entitlementOverride.description, "M07EntitlementOverride(<redacted>)")
        XCTAssertEqual(profileOverride.debugDescription, "M07ProtectedProfileOverride(<redacted>)")
        XCTAssertFalse(String(reflecting: application).contains("application-identifier"))

        let wrongKind = try fixture.artifact("png", byteCount: 64)
        assertFailure(.invalidInput) {
            _ = try M07ProtectedProfileOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"), protectedProfile: wrongKind
            )
        }
        let oversized = try fixture.artifact("mobileprovision", byteCount: ArchivePolicy.maximumEntryExpandedBytes + 1)
        assertFailure(.invalidInput) {
            _ = try M07ProtectedProfileOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"), protectedProfile: oversized
            )
        }
        let tooMany = try (0..<ProvisionRequest.maximumTargets + 1).map { index in
            try M07EntitlementOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.t\(index)"),
                requestedEntitlements: try ProvisioningEntitlements(entries: [])
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 4), entitlementOverrides: tooMany
            )
        }
    }

    func testMigrationResourceAccountingIncludesProvenanceAndIsOverflowSafe() throws {
        let fixture = try M07Fixture()
        let scopeBytes = fixture.globalScope.identity.installationID.rawValue.uuidString.utf8.count
        let globalEntries = try boundedUnknownGlobalEntries(
            totalBudget: ConfigSnapshot.maximumCompatibilityBytes,
            provenanceBytes: scopeBytes,
            scope: fixture.globalScope
        )
        let atLimit = try M07Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: globalEntries
        )
        XCTAssertEqual(atLimit.unconsumedLegacyEntries.count, globalEntries.count)
        let overLimit = try boundedUnknownGlobalEntries(
            totalBudget: ConfigSnapshot.maximumCompatibilityBytes + 1,
            provenanceBytes: scopeBytes,
            scope: fixture.globalScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(1), targetScope: fixture.globalScope, entries: overLimit
            )
        }

        let applicationScopeBytes = 36 + 36 + 36 + "com.example.app".utf8.count
        let appEntries = try boundedUnknownApplicationEntries(
            totalBudget: ConfigSnapshot.maximumCompatibilityBytes,
            provenanceBytes: applicationScopeBytes,
            scope: fixture.appScope
        )
        let ownerState = try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 1), entries: appEntries
        )
        XCTAssertEqual(ownerState.unconsumedLegacyEntries.count, appEntries.count)
        let appOverLimit = try boundedUnknownApplicationEntries(
            totalBudget: ConfigSnapshot.maximumCompatibilityBytes + 1,
            provenanceBytes: applicationScopeBytes,
            scope: fixture.appScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1), entries: appOverLimit
            )
        }
    }

    func testOpaqueMigrationBoundariesIncludeUnicodeProvenanceAndEntryCount() throws {
        let fixture = try M07Fixture()

        func text(withUTF8ByteCount count: Int) -> String {
            String(repeating: "é", count: count / 2) + (count.isMultiple(of: 2) ? "" : "x")
        }
        func globalEntries(totalBytes: Int) throws -> [M07LegacySettingEntry] {
            let count = ConfigSnapshot.maximumCompatibilityEntries
            let keys = (0..<count).map { "futureé_\($0)" }
            let provenanceBytes = fixture.globalScope.identity.installationID.rawValue.uuidString.utf8.count
            let payloadBytes = totalBytes - (keys.reduce(0) { $0 + $1.utf8.count }) - count * provenanceBytes
            let each = payloadBytes / count
            let remainder = payloadBytes % count
            return try keys.enumerated().map { index, key in
                try M07LegacySettingEntry(
                    key: key,
                    value: SettingValue(string: text(withUTF8ByteCount: each + (index < remainder ? 1 : 0))),
                    sourceScopeProvenance: fixture.globalScope
                )
            }
        }
        func ownerEntries(totalBytes: Int) throws -> [M07LegacyApplicationSettingEntry] {
            let count = ConfigSnapshot.maximumCompatibilityEntries
            let keys = (0..<count).map { "futureé_\($0)" }
            let provenanceBytes = 36 + 36 + 36 + "com.example.app".utf8.count
            let payloadBytes = totalBytes - (keys.reduce(0) { $0 + $1.utf8.count }) - count * provenanceBytes
            let each = payloadBytes / count
            let remainder = payloadBytes % count
            return try keys.enumerated().map { index, key in
                try M07LegacyApplicationSettingEntry(
                    key: key,
                    value: .opaque(try SettingValue(
                        string: text(withUTF8ByteCount: each + (index < remainder ? 1 : 0))
                    )),
                    sourceScopeProvenance: fixture.appScope
                )
            }
        }

        let maximumGlobal = try globalEntries(totalBytes: ConfigSnapshot.maximumCompatibilityBytes)
        let maximumGlobalResult = try M07Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: maximumGlobal
        )
        XCTAssertEqual(maximumGlobalResult.unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)
        let globalShuffle = maximumGlobal.indices.sorted { ($0 * 73) % maximumGlobal.count < ($1 * 73) % maximumGlobal.count }
            .map { maximumGlobal[$0] }
        XCTAssertEqual(maximumGlobalResult, try M07Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: globalShuffle
        ))
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(1), targetScope: fixture.globalScope,
                entries: globalEntries(totalBytes: ConfigSnapshot.maximumCompatibilityBytes + 1)
            )
        }

        let maximumOwner = try ownerEntries(totalBytes: ConfigSnapshot.maximumCompatibilityBytes)
        XCTAssertEqual(try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 1), entries: maximumOwner
        ).unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 1),
                entries: ownerEntries(totalBytes: ConfigSnapshot.maximumCompatibilityBytes + 1)
            )
        }

        let globalMaximumCount = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M07LegacySettingEntry(
                key: "unknown_\(index)", value: SettingValue(string: ""),
                sourceScopeProvenance: fixture.globalScope
            )
        }
        XCTAssertEqual(try M07Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: globalMaximumCount
        ).unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)
        let globalOverCount = try globalMaximumCount + [
            M07LegacySettingEntry(key: "unknown_extra", value: SettingValue(string: ""), sourceScopeProvenance: fixture.globalScope)
        ]
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(1), targetScope: fixture.globalScope, entries: globalOverCount
            )
        }
        let duplicateGlobal = try M07LegacySettingEntry(
            key: "UNKNOWN_0", value: SettingValue(string: "different"), sourceScopeProvenance: fixture.globalScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(1), targetScope: fixture.globalScope,
                entries: [globalMaximumCount[0], duplicateGlobal]
            )
        }

        let ownerMaximumCount = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M07LegacyApplicationSettingEntry(
                key: "unknown_\(index)", value: .opaque(try SettingValue(string: "")),
                sourceScopeProvenance: fixture.appScope
            )
        }
        let ownerMigration = try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 2), entries: ownerMaximumCount
        )
        XCTAssertEqual(ownerMigration.unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)
        XCTAssertEqual(ownerMigration, try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 2), entries: ownerMaximumCount.reversed()
        ))
        let ownerShuffle = ownerMaximumCount.indices.sorted { ($0 * 73) % ownerMaximumCount.count < ($1 * 73) % ownerMaximumCount.count }
            .map { ownerMaximumCount[$0] }
        XCTAssertEqual(ownerMigration, try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 2), entries: ownerShuffle
        ))
        let ownerOverCount = try ownerMaximumCount + [
            M07LegacyApplicationSettingEntry(
                key: "unknown_extra", value: .opaque(try SettingValue(string: "")),
                sourceScopeProvenance: fixture.appScope
            )
        ]
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2), entries: ownerOverCount
            )
        }

        let emptyOpaque = try M07LegacyApplicationSettingEntry(
            key: "unknown.empty", value: .opaque(try SettingValue(string: "")),
            sourceScopeProvenance: fixture.appScope
        )
        let maximumOpaque = try M07LegacyApplicationSettingEntry(
            key: "unknown.maximum", value: .opaque(try SettingValue(string: String(repeating: "x", count: 4_096))),
            sourceScopeProvenance: fixture.appScope
        )
        XCTAssertEqual(try M07Settings.migrateOwnerState(
            sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 3), entries: [emptyOpaque, maximumOpaque]
        ).unconsumedLegacyEntries, [emptyOpaque, maximumOpaque].sorted { $0.key < $1.key })

        let duplicateUnknown = try M07LegacyApplicationSettingEntry(
            key: "UNKNOWN.EMPTY", value: .opaque(try SettingValue(string: "different")),
            sourceScopeProvenance: fixture.appScope
        )
        assertFailure(.invalidInput) {
            _ = try M07Settings.migrateOwnerState(
                sourceSchema: .ownerV1(1), targetScope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 3), entries: [emptyOpaque, duplicateUnknown]
            )
        }
        assertFailure(.invalidInput) {
            _ = try SettingValue(string: String(repeating: "x", count: SettingValue.maximumStringBytes + 1))
        }
    }

    func testTeamPolicyDoesNotTurnUnknownOrMismatchedMembershipIntoAuthority() throws {
        let fixture = try M07Fixture()
        let global = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 1), expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 1)
        )
        let accountID = AccountID(rawValue: M07Fixture.uuid(51))
        let teamID = AppleTeamID(rawValue: "TEAM12345")
        let accountTeam = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let ref = TeamMembershipReference(
            membershipID: TeamMembershipID(rawValue: M07Fixture.uuid(52)),
            accountTeam: accountTeam,
            revision: TeamMembershipRevision(rawValue: 3)
        )
        let free = try TeamMembershipSnapshot(
            reference: ref, displayName: "Team", kind: .individual, program: .free,
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(try global.appGroupIDFixPolicy(membership: free, expectedMembership: ref), .requiredByFreeTeamPolicy)
        let unknown = try TeamMembershipSnapshot(
            reference: ref, displayName: "Team", kind: .unknown, program: .unknown,
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(try global.appGroupIDFixPolicy(membership: unknown, expectedMembership: ref), .requiresCurrentTeamClassification)
        let staleRef = TeamMembershipReference(
            membershipID: ref.membershipID, accountTeam: accountTeam, revision: TeamMembershipRevision(rawValue: 4)
        )
        assertFailure(.staleGeneration) {
            _ = try global.appGroupIDFixPolicy(membership: free, expectedMembership: staleRef)
        }
    }

    func testTeamPolicyEffectiveResultCoversFreePaidAndUnknownMembership() throws {
        let fixture = try M07Fixture()
        let global = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 1, settings: [fixture.setting("SET-050", SettingValue(boolean: true))]),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 1)
        )
        let accountTeam = AccountTeamKey(
            accountID: AccountID(rawValue: M07Fixture.uuid(151)),
            appleTeamID: AppleTeamID(rawValue: "TEAM12345")
        )
        let reference = TeamMembershipReference(
            membershipID: TeamMembershipID(rawValue: M07Fixture.uuid(152)),
            accountTeam: accountTeam,
            revision: TeamMembershipRevision(rawValue: 7)
        )
        func membership(_ program: AppleDeveloperProgram) throws -> TeamMembershipSnapshot {
            try TeamMembershipSnapshot(
                reference: reference,
                displayName: "Team",
                kind: .individual,
                program: program,
                fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
        }

        XCTAssertEqual(
            try global.appGroupIDFixPolicy(membership: membership(.free), expectedMembership: reference),
            .requiredByFreeTeamPolicy
        )
        XCTAssertEqual(
            try global.appGroupIDFixPolicy(membership: membership(.paid), expectedMembership: reference),
            .requested(true)
        )
        XCTAssertEqual(
            try global.appGroupIDFixPolicy(membership: membership(.unknown), expectedMembership: reference),
            .requiresCurrentTeamClassification
        )

        let disabledGlobal = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 2, settings: [fixture.setting("SET-050", SettingValue(boolean: false))]),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 2)
        )
        XCTAssertEqual(
            try disabledGlobal.appGroupIDFixPolicy(membership: membership(.free), expectedMembership: reference),
            .requiredByFreeTeamPolicy
        )
        XCTAssertEqual(
            try disabledGlobal.appGroupIDFixPolicy(membership: membership(.paid), expectedMembership: reference),
            .requested(false)
        )
        XCTAssertEqual(
            try disabledGlobal.appGroupIDFixPolicy(membership: membership(.unknown), expectedMembership: reference),
            .requiresCurrentTeamClassification
        )

        let wrongAccount = TeamMembershipReference(
            membershipID: reference.membershipID,
            accountTeam: AccountTeamKey(accountID: AccountID(rawValue: M07Fixture.uuid(153)), appleTeamID: accountTeam.appleTeamID),
            revision: reference.revision
        )
        assertFailure(.staleGeneration) {
            _ = try global.appGroupIDFixPolicy(membership: membership(.paid), expectedMembership: wrongAccount)
        }
        let wrongTeam = TeamMembershipReference(
            membershipID: reference.membershipID,
            accountTeam: AccountTeamKey(accountID: accountTeam.accountID, appleTeamID: AppleTeamID(rawValue: "TEAM54321")),
            revision: reference.revision
        )
        assertFailure(.staleGeneration) {
            _ = try global.appGroupIDFixPolicy(membership: membership(.paid), expectedMembership: wrongTeam)
        }
    }

    func testFrozenProvisioningConfigurationBindsInstallationRevisionAndSessionContext() throws {
        let fixture = try M07Fixture()
        let global = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 20, settings: [fixture.setting("SET-041", SettingValue(boolean: true))]),
            expectedScope: fixture.globalScope, expectedRevision: ConfigurationRevision(rawValue: 20)
        )
        let app = try M07ApplicationConfiguration(
            scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 7),
            customBundleIdentifier: EffectiveBundleID(rawValue: "com.example.custom")
        )
        let context = try fixture.context(configurationRevision: 20)
        let session = M07ProvisioningSessionPreferences(context: context)
        let frozen = try M07FrozenProvisioningConfiguration(
            global: global, application: app, session: session, context: context,
            expectedApplicationScope: fixture.appScope
        )
        XCTAssertTrue(frozen.global.requestedEntitlementCustomization)
        XCTAssertEqual(frozen.application.revision.rawValue, 7)
        XCTAssertTrue(frozen.session.appendTeamID)

        let sessionOverride = M07ProvisioningSessionPreferences(appendTeamID: false, context: context)
        XCTAssertFalse(sessionOverride.appendTeamID)
        XCTAssertTrue(frozen.session.appendTeamID, "A later session preference value must not mutate a frozen projection.")

        let otherSessionContext = try FrozenContext(
            operationID: OperationID(rawValue: M07Fixture.uuid(71)),
            scope: context.scope,
            configurationRevision: context.configurationRevision,
            generations: context.generations,
            deadline: context.deadline,
            interactionPolicy: context.interactionPolicy,
            planDigests: context.planDigests
        )
        assertFailure(.staleGeneration) {
            _ = try M07FrozenProvisioningConfiguration(
                global: global, application: app,
                session: M07ProvisioningSessionPreferences(context: otherSessionContext),
                context: context, expectedApplicationScope: fixture.appScope
            )
        }

        let laterGlobal = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 21), expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 21)
        )
        let laterApp = try M07ApplicationConfiguration(
            scope: fixture.appScope, revision: ConfigurationRevision(rawValue: 8)
        )
        XCTAssertFalse(laterGlobal.requestedEntitlementCustomization)
        XCTAssertEqual(laterApp.revision.rawValue, 8)
        XCTAssertTrue(frozen.global.requestedEntitlementCustomization)
        XCTAssertEqual(frozen.application.revision.rawValue, 7)

        let staleContext = try fixture.context(configurationRevision: 21)
        assertFailure(.staleGeneration) {
            _ = try M07FrozenProvisioningConfiguration(
                global: global, application: app,
                session: M07ProvisioningSessionPreferences(context: staleContext),
                context: staleContext, expectedApplicationScope: fixture.appScope
            )
        }
        let otherAppScope = try fixture.otherAppScope()
        assertFailure(.staleGeneration) {
            _ = try M07FrozenProvisioningConfiguration(
                global: global, application: app, session: session, context: context,
                expectedApplicationScope: otherAppScope
            )
        }
    }

    func testFrozenProvisioningConfigurationRejectsCoordinatedApplicationContextMismatch() throws {
        let fixture = try M07Fixture()
        let global = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 30),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 30)
        )
        let originalScopeContext = try fixture.context(
            configurationRevision: 30,
            scope: fixture.appScope.identity
        )
        let differentApplicationScope = try fixture.sameInstallationOtherAppScope()
        let differentApplication = try M07ApplicationConfiguration(
            scope: differentApplicationScope,
            revision: ConfigurationRevision(rawValue: 2)
        )

        // A matching caller expectation must not detach the frozen app value from a context
        // that already identifies a different application.
        assertFailure(.staleGeneration) {
            _ = try M07FrozenProvisioningConfiguration(
                global: global,
                application: differentApplication,
                session: M07ProvisioningSessionPreferences(context: originalScopeContext),
                context: originalScopeContext,
                expectedApplicationScope: differentApplicationScope
            )
        }
    }

    func testFrozenProvisioningConfigurationRejectsDifferentDeviceContextForInstalledApp() throws {
        let fixture = try M07Fixture()
        let global = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 31),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 31)
        )
        let application = try M07ApplicationConfiguration(
            scope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 4)
        )
        let otherDeviceContext = try fixture.context(
            configurationRevision: 31,
            scope: Scope(installationID: fixture.installationID, deviceID: DeviceID(rawValue: M07Fixture.uuid(99)))
        )

        assertFailure(.staleGeneration) {
            _ = try M07FrozenProvisioningConfiguration(
                global: global,
                application: application,
                session: M07ProvisioningSessionPreferences(context: otherDeviceContext),
                context: otherDeviceContext,
                expectedApplicationScope: fixture.appScope
            )
        }
    }

    func testFrozenProvisioningConfigurationRejectsConflictingAccountAndTeamContext() throws {
        let fixture = try M07Fixture()
        let deviceID = DeviceID(rawValue: M07Fixture.uuid(72))
        let appID = ApplicationScopeID.installed(InstalledApplicationKey(
            deviceID: deviceID,
            effectiveBundleID: EffectiveBundleID(rawValue: "com.example.scoped")
        ))
        let expectedScope = try SettingScope(identity: Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: M07Fixture.uuid(73)),
            teamID: AppleTeamID(rawValue: "TEAM00001"),
            deviceID: deviceID,
            appID: appID
        ))
        let otherContextScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: M07Fixture.uuid(74)),
            teamID: AppleTeamID(rawValue: "TEAM00002"),
            deviceID: deviceID,
            appID: appID
        )
        let global = try M07GlobalConfiguration(
            snapshot: fixture.snapshot(revision: 32),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 32)
        )
        let application = try M07ApplicationConfiguration(
            scope: expectedScope,
            revision: ConfigurationRevision(rawValue: 5)
        )
        let context = try fixture.context(configurationRevision: 32, scope: otherContextScope)

        assertFailure(.staleGeneration) {
            _ = try M07FrozenProvisioningConfiguration(
                global: global,
                application: application,
                session: M07ProvisioningSessionPreferences(context: context),
                context: context,
                expectedApplicationScope: expectedScope
            )
        }
    }

    func testProtectedProfileReferenceUsesArtifactBoundsAndDoesNotRequireManifest() throws {
        let fixture = try M07Fixture()
        let digest = try SHA256Digest(bytes: Data(repeating: 91, count: 32))
        let noManifest = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest),
                kind: ArtifactKindID("mobileprovision")
            ),
            byteCount: ArchivePolicy.maximumEntryExpandedBytes,
            storageReferenceID: M07Fixture.uuid(91)
        )
        let maximum = try M07ProtectedProfileOverride(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"),
            protectedProfile: noManifest
        )
        let minimum = try fixture.artifact("mobileprovision", byteCount: 1)
        XCTAssertEqual(maximum.protectedProfile.byteCount, ArchivePolicy.maximumEntryExpandedBytes)
        XCTAssertNil(maximum.protectedProfile.manifestID)
        XCTAssertEqual(try M07ProtectedProfileOverride(
            bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.minimum"),
            protectedProfile: minimum
        ).protectedProfile.byteCount, 1)

        do {
            _ = try ArtifactRef(
                id: ArtifactID(
                    digest: ArtifactContentDigest(digest: digest),
                    kind: ArtifactKindID("mobileprovision")
                ),
                byteCount: 0,
                storageReferenceID: M07Fixture.uuid(92)
            )
            XCTFail("Expected zero-byte artifact rejection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .invalidInput)
        } catch {
            XCTFail("Expected typed artifact failure.")
        }
        let maximumCount = try (0..<ProvisionRequest.maximumTargets).map { index in
            try M07ProtectedProfileOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app.r\(index)"),
                protectedProfile: noManifest
            )
        }
        XCTAssertEqual(try M07ApplicationConfiguration(
            scope: fixture.appScope,
            revision: ConfigurationRevision(rawValue: 2),
            protectedProfileOverrides: maximumCount
        ).protectedProfileOverrides?.count, ProvisionRequest.maximumTargets)

        let oversizedReference = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest),
                kind: ArtifactKindID("mobileprovision")
            ),
            byteCount: ArchivePolicy.maximumEntryExpandedBytes + 1,
            storageReferenceID: M07Fixture.uuid(93)
        )
        assertFailure(.invalidInput) {
            _ = try M07ProtectedProfileOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"),
                protectedProfile: oversizedReference
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07ProtectedProfileOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "com.example.app"),
                protectedProfile: fixture.artifact("unrelated", byteCount: 1)
            )
        }
        assertFailure(.invalidInput) {
            _ = try M07ProtectedProfileOverride(
                bundleIdentifier: EffectiveBundleID(rawValue: "not a bundle id"),
                protectedProfile: minimum
            )
        }
        let firstOverride = try XCTUnwrap(maximumCount.first)
        assertFailure(.invalidInput) {
            _ = try M07ApplicationConfiguration(
                scope: fixture.appScope,
                revision: ConfigurationRevision(rawValue: 2),
                protectedProfileOverrides: [firstOverride, firstOverride]
            )
        }
    }

    func testFailuresAndMigrationRepresentationsRedactPrivateValues() throws {
        let fixture = try M07Fixture()
        let secret = "M07-PRIVATE-SENTINEL-8d2b"
        let entry = try M07LegacySettingEntry(
            key: "private.\(secret)", value: SettingValue(string: secret), sourceScopeProvenance: fixture.otherGlobalScope
        )
        XCTAssertFalse(entry.description.contains(secret))
        XCTAssertFalse(String(reflecting: entry).contains(secret))
        do {
            _ = try M07Settings.migrateConfiguration(
                sourceSchema: .version(1), targetScope: fixture.globalScope, entries: [entry]
            )
            XCTFail("Expected stale provenance rejection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, .staleGeneration)
            XCTAssertFalse(String(describing: failure).contains(secret))
            XCTAssertFalse(String(reflecting: failure).contains(secret))
        }
    }

    private func assertFailure(
        _ code: FailureCode,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            XCTFail("Expected Failure((code)).", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, code, file: file, line: line)
        } catch {
            XCTFail("Expected Failure((code)); received (type(of: error)).", file: file, line: line)
        }
    }

    private func boundedUnknownGlobalEntries(
        totalBudget: Int,
        provenanceBytes: Int,
        scope: SettingScope
    ) throws -> [M07LegacySettingEntry] {
        try (0..<16).map { index in
            let key = String(format: "opaque%02d", index)
            return try M07LegacySettingEntry(
                key: key,
                value: SettingValue(string: String(repeating: "x", count: globalValueLength(
                    index: index, budget: totalBudget, provenanceBytes: provenanceBytes,
                    totalKeyBytes: (0..<16).reduce(0) { $0 + String(format: "opaque%02d", $1).utf8.count }
                ))),
                sourceScopeProvenance: scope
            )
        }
    }

    private func boundedUnknownApplicationEntries(
        totalBudget: Int,
        provenanceBytes: Int,
        scope: SettingScope
    ) throws -> [M07LegacyApplicationSettingEntry] {
        let keyBytes = (0..<16).reduce(0) { $0 + String(format: "future%02d", $1).utf8.count }
        let retainedProvenanceBytes = provenanceBytes * 16
        let each = (totalBudget - retainedProvenanceBytes - keyBytes) / 16
        let remainder = (totalBudget - retainedProvenanceBytes - keyBytes) % 16
        return try (0..<16).map { index in
            try M07LegacyApplicationSettingEntry(
                key: String(format: "future%02d", index),
                value: .opaque(try SettingValue(string: String(repeating: "x", count: each + (index < remainder ? 1 : 0)))),
                sourceScopeProvenance: scope
            )
        }
    }

    private func globalValueLength(index: Int, budget: Int, provenanceBytes: Int, totalKeyBytes: Int) -> Int {
        let retainedProvenanceBytes = provenanceBytes * 16
        let each = (budget - retainedProvenanceBytes - totalKeyBytes) / 16
        let remainder = (budget - retainedProvenanceBytes - totalKeyBytes) % 16
        return each + (index < remainder ? 1 : 0)
    }
}

private struct M07Fixture {
    let installationID = InstallationID(rawValue: uuid(1))
    let globalScope: SettingScope
    let deviceScope: SettingScope
    let otherGlobalScope: SettingScope
    let appScope: SettingScope

    init() throws {
        globalScope = try SettingScope(installationID: installationID)
        deviceScope = try SettingScope(installationID: installationID, deviceID: DeviceID(rawValue: Self.uuid(2)))
        otherGlobalScope = try SettingScope(installationID: InstallationID(rawValue: Self.uuid(3)))
        appScope = try Self.makeAppScope(installationID: installationID, device: Self.uuid(4), bundleID: "com.example.app")
    }

    func otherAppScope() throws -> SettingScope {
        try Self.makeAppScope(installationID: InstallationID(rawValue: Self.uuid(5)), device: Self.uuid(6), bundleID: "com.example.app")
    }

    func sameInstallationOtherAppScope() throws -> SettingScope {
        try Self.makeAppScope(installationID: installationID, device: Self.uuid(4), bundleID: "com.example.other")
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

    func setting(_ id: String, _ value: SettingValue, owner: ConfigurationModule = .provisioning) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(id), scope: globalScope),
            value: value,
            businessOwner: owner
        )
    }

    func context(configurationRevision: UInt64) throws -> FrozenContext {
        try context(configurationRevision: configurationRevision, scope: globalScope.identity)
    }

    func context(configurationRevision: UInt64, scope: Scope) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(7)),
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: configurationRevision),
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_900_000_000)),
            interactionPolicy: .foreground
        )
    }

    func artifact(_ kind: String, byteCount: UInt64) throws -> ArtifactRef {
        let digest = try SHA256Digest(bytes: Data(repeating: 8, count: 32))
        return try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest), kind: ArtifactKindID(kind)),
            byteCount: byteCount,
            manifestID: ManifestID(digest: digest),
            storageReferenceID: Self.uuid(8)
        )
    }

    func profileID(_ tail: UInt8) throws -> ProfileID {
        ProfileID(digest: try SHA256Digest(bytes: Data(repeating: tail, count: 32)))
    }

    func profilePlanDigest(_ tail: UInt8) throws -> ProfilePlanDigest {
        ProfilePlanDigest(digest: try SHA256Digest(bytes: Data(repeating: tail, count: 32)))
    }

    func bundleTargets() throws -> [BundleTarget] {
        let appPath = try BundleRelativePath(rawValue: "Payload/App.app")
        let extensionPath = try BundleRelativePath(rawValue: "Payload/App.app/PlugIns/Share.appex")
        let emptyEntitlements = try ProvisioningEntitlements(entries: [])
        return [
            try BundleTarget(
                path: appPath,
                kind: .application,
                originalBundleID: OriginalBundleID(rawValue: "com.example.app"),
                effectiveBundleID: EffectiveBundleID(rawValue: "com.example.app"),
                entitlements: emptyEntitlements
            ),
            try BundleTarget(
                path: extensionPath,
                kind: .appExtension,
                parentPath: appPath,
                originalBundleID: OriginalBundleID(rawValue: "com.example.app.share"),
                effectiveBundleID: EffectiveBundleID(rawValue: "com.example.app.share"),
                entitlements: emptyEntitlements
            )
        ]
    }

    private static func makeAppScope(installationID: InstallationID, device: UUID, bundleID: String) throws -> SettingScope {
        let deviceID = DeviceID(rawValue: device)
        return try SettingScope(
            installationID: installationID,
            deviceID: deviceID,
            appID: .installed(InstalledApplicationKey(
                deviceID: deviceID,
                effectiveBundleID: EffectiveBundleID(rawValue: bundleID)
            ))
        )
    }

    static func uuid(_ tail: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, tail))
    }
}

private actor M07ConfigurationPortStub: ConfigurationPort {
    private let value: ConfigSnapshot
    private var reads = 0
    private var mutations = 0

    init(snapshot: ConfigSnapshot) { value = snapshot }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        reads += 1
        return value
    }

    func readCount() -> Int { reads }
    func mutationCount() -> Int { mutations }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        mutations += 1
        throw CancellationError()
    }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        mutations += 1
        throw CancellationError()
    }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        mutations += 1
        throw CancellationError()
    }
}

private actor M07SnapshotGatePort: ConfigurationPort {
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
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        mutations += 1
        throw CancellationError()
    }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        mutations += 1
        throw CancellationError()
    }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        mutations += 1
        throw CancellationError()
    }
}

private actor M07TaskStartGate {
    private var released = false
    private var registered = false
    private var waitContinuation: CheckedContinuation<Void, Never>?
    private var registrationContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        registered = true
        registrationContinuation?.resume()
        registrationContinuation = nil
        if released { return }
        await withCheckedContinuation { waitContinuation = $0 }
    }

    func waitUntilRegistered() async {
        guard !registered else { return }
        await withCheckedContinuation { registrationContinuation = $0 }
    }

    func release() {
        released = true
        waitContinuation?.resume()
        waitContinuation = nil
    }
}
