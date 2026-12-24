import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0004Tests: XCTestCase {
    func testConfigurationDescriptorsMatchM01DefaultsOwnersScopesAndEffects() throws {
        let descriptors = try M01Settings.configurationDescriptors()
        XCTAssertEqual(Set(descriptors.map(\.id.rawValue)), ["SET-040", "SET-042", "SET-089", "SET-100"])
        XCTAssertEqual(try M01Settings.configurationRegistry().descriptors.count, 4)

        let info = try descriptor("SET-040")
        XCTAssertEqual(info.aliases, ["preferSheetForInfoPlistCustomization"])
        XCTAssertEqual(info.valueKind, .boolean)
        XCTAssertEqual(info.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(info.acceptedOverride, .absent)
        XCTAssertEqual(info.defaultOrigin, .upstream)
        XCTAssertEqual(info.businessOwner, .application)
        XCTAssertEqual(info.writer, .configuration)
        XCTAssertEqual(info.scopes, [.global])
        XCTAssertEqual(info.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(info.definition.effect, .applyLive)
        XCTAssertEqual(info.definition.transition, .reprobe)

        let entitlements = try descriptor("SET-042")
        XCTAssertEqual(entitlements.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(entitlements.acceptedOverride, .absent)
        XCTAssertEqual(entitlements.aliases, ["preferSheetForEntitlementsCustomization"])
        XCTAssertEqual(entitlements.definition.effect, .applyLive)
        XCTAssertEqual(entitlements.definition.transition, .reprobe)

        let wireGuard = try descriptor("SET-089")
        XCTAssertEqual(wireGuard.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(wireGuard.scopes, [.device])
        XCTAssertEqual(wireGuard.definition.effect, .drainOwnerWork)
        XCTAssertEqual(wireGuard.definition.transition, .drain)
        XCTAssertEqual(wireGuard.writer, .configuration)

        let theme = try descriptor("SET-100")
        XCTAssertEqual(theme.valueKind, .string)
        XCTAssertEqual(theme.upstreamDefault, .absent)
        XCTAssertEqual(theme.acceptedOverride, .absent)
        XCTAssertEqual(theme.valueConstraint, .rgbOrRgbaHex)
        XCTAssertEqual(theme.definition.effect, .applyLive)
        XCTAssertEqual(theme.definition.transition, .reprobe)
        XCTAssertFalse(theme.definition.requiresExplicitAuthorization)
        XCTAssertTrue(wireGuard.definition.requiresExplicitAuthorization)
        XCTAssertEqual(M01Settings.defaultThemeAssetName, "Primary")
    }

    func testInternalAndSystemOwnedSettingsAreNotM02DurablePreferences() throws {
        let configurationIDs = Set(try M01Settings.configurationDescriptors().map(\.id.rawValue))
        XCTAssertFalse(configurationIDs.contains("SET-001"))
        XCTAssertFalse(configurationIDs.contains("SET-002"))
        XCTAssertFalse(configurationIDs.contains("SET-138"))

        let internalDescriptors = try M01Settings.ownerStateDescriptors()
        XCTAssertEqual(Set(internalDescriptors.map(\.id.rawValue)), ["SET-001", "SET-002"])
        let firstLaunch = try XCTUnwrap(internalDescriptors.first { $0.id.rawValue == "SET-001" })
        XCTAssertEqual(firstLaunch.valueKind, .date)
        XCTAssertEqual(firstLaunch.upstreamDefault, .absent)
        XCTAssertEqual(firstLaunch.writer, .application)
        XCTAssertEqual(firstLaunch.definition.migration, .ownerReconstruction)

        let onboarding = try XCTUnwrap(internalDescriptors.first { $0.id.rawValue == "SET-002" })
        XCTAssertEqual(onboarding.valueKind, .boolean)
        XCTAssertEqual(onboarding.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(onboarding.writer, .application)
        XCTAssertEqual(onboarding.definition.effect, .none)

        let osIcon = try M01Settings.osOwnedAlternateIconDescriptor()
        XCTAssertEqual(osIcon.id.rawValue, "SET-138")
        XCTAssertEqual(osIcon.writer, .application)
        XCTAssertEqual(osIcon.definition.migration, .none)
        XCTAssertEqual(osIcon.definition.effect, .ownerManaged)
        XCTAssertEqual(osIcon.upstreamDefault, .absent)

        let m02Registry = try M01Settings.configurationRegistry()
        let scope = try globalScope()
        let firstLaunchChange = SettingChange.set(
            try SettingValue(date: Date(timeIntervalSince1970: 1_700_000_000)),
            for: SettingIdentity(id: firstLaunch.id, scope: scope)
        )
        XCTAssertEqual(firstLaunch.accepts(firstLaunchChange.identity, action: firstLaunchChange.action), .wrongWriter)
        XCTAssertNil(m02Registry.descriptor(for: firstLaunch.id))
        XCTAssertNil(m02Registry.descriptor(for: osIcon.id))
    }

    func testAbsentValuesResolveExactDefaultsIntoImmutableNextRevision() throws {
        let fixture = try SchemaFixture()
        let result = try fixture.validate(entries: [])

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.proposedSnapshotID?.revision.rawValue, 8)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-040"))?.value.booleanValue, true)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-042"))?.value.booleanValue, true)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-089")), nil)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-100")), nil)
        XCTAssertEqual(result.diff.entries.count, 2)
        XCTAssertTrue(result.diff.entries.allSatisfy { $0.newOrigin == .upstreamDefault })
        XCTAssertTrue(fixture.current.settings.isEmpty)
        XCTAssertEqual(fixture.current.revision.rawValue, 7)
    }

    func testAliasesMigrateAndNormalizeValidCandidatesBeforeOwnerDelivery() throws {
        let fixture = try SchemaFixture()
        let result = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "preferSheetForInfoPlistCustomization", value: .boolean(false)),
            SettingCandidateEntry(identifier: "userCustomThemeHex", value: .string("  #a1b2c3  "))
        ])

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.proposedSnapshotID?.revision.rawValue, 8)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-040"))?.value.booleanValue, false)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-100"))?.value.stringValue, "A1B2C3")
        XCTAssertEqual(result.normalizedChanges.count, 2)
        XCTAssertEqual(result.normalizedChanges.first { $0.identity.id.rawValue == "SET-100" }?.action,
                       .set(try SettingValue(string: "A1B2C3")))
        XCTAssertEqual(Set(result.normalizedChanges.compactMap { fixture.schema.registry.descriptor(for: $0.identity.id)?.businessOwner }), [.application])
        XCTAssertEqual(Set(result.normalizedChanges.compactMap { fixture.schema.registry.descriptor(for: $0.identity.id)?.definition.effect }), [.applyLive])
        XCTAssertEqual(Set(result.normalizedChanges.compactMap { fixture.schema.registry.descriptor(for: $0.identity.id)?.definition.transition }), [.reprobe])
        XCTAssertFalse(fixture.current.settings.contains { $0.identity.id.rawValue == "SET-100" })
    }

    func testThemeHexAcceptsOnlyBoundedASCIIHexAndCanonicalizes() throws {
        XCTAssertEqual(try M01ThemeHex(" #aBc123 ").value, "ABC123")
        XCTAssertEqual(try M01ThemeHex("0011aAbB").value, "0011AABB")
        for invalid in ["", "#", "ABCDE", "ABCDEFG", "#1234567", "#123456789", "#12GG56", "１２３４５６"] {
            XCTAssertThrowsError(try M01ThemeHex(invalid), invalid)
        }
        XCTAssertFalse(String(describing: try M01ThemeHex("#AABBCC")).contains("AABBCC"))
    }

    func testInvalidTypeBoundaryAndUnknownCandidateRejectWholeSnapshot() throws {
        let fixture = try SchemaFixture()
        let result = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-040", value: .boolean(false)),
            SettingCandidateEntry(identifier: "SET-100", value: .string("not-a-color"))
        ])
        XCTAssertFalse(result.isValid)
        XCTAssertNil(result.proposedSnapshot)
        XCTAssertTrue(result.normalizedChanges.isEmpty)
        XCTAssertEqual(fixture.current.settings.count, 0)

        let wrongType = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-040", value: .string("false"))
        ])
        XCTAssertFalse(wrongType.isValid)
        XCTAssertTrue(wrongType.issues.contains { $0.code == .wrongValueType })

        let unknown = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-999", value: .boolean(true))
        ])
        XCTAssertFalse(unknown.isValid)
        XCTAssertTrue(unknown.issues.contains { $0.code == .unknownIdentifier })
    }

    func testDuplicateAliasConflictIsRejectedAndStaleRevisionFailsClosed() throws {
        let fixture = try SchemaFixture()
        let duplicate = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-040", value: .boolean(false)),
            SettingCandidateEntry(identifier: "preferSheetForInfoPlistCustomization", value: .boolean(true))
        ])
        XCTAssertFalse(duplicate.isValid)
        XCTAssertNil(duplicate.proposedSnapshot)
        XCTAssertTrue(duplicate.issues.contains { $0.code == .aliasConflict })

        XCTAssertThrowsError(try fixture.validate(
            entries: [SettingCandidateEntry(identifier: "SET-040", value: .boolean(false))],
            baseRevision: 6
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testDeviceSettingIsScopedAndCarriesDrainOnlyEffect() throws {
        let fixture = try SchemaFixture(device: true)
        let result = try fixture.validate(entries: [])
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-089"))?.value.booleanValue, false)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-040")), nil)

        let change = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "alwaysShowWireGuardConfig", value: .boolean(true))
        ])
        XCTAssertTrue(change.isValid)
        XCTAssertEqual(Set(change.normalizedChanges.compactMap { fixture.schema.registry.descriptor(for: $0.identity.id)?.businessOwner }), [.application])
        XCTAssertEqual(Set(change.normalizedChanges.compactMap { fixture.schema.registry.descriptor(for: $0.identity.id)?.definition.effect }), [.drainOwnerWork])
        XCTAssertEqual(Set(change.normalizedChanges.compactMap { fixture.schema.registry.descriptor(for: $0.identity.id)?.definition.transition }), [.drain])

        let global = try SchemaFixture()
        let wrongScope = try global.validate(entries: [
            SettingCandidateEntry(identifier: "SET-089", value: .boolean(true))
        ])
        XCTAssertFalse(wrongScope.isValid)
        XCTAssertTrue(wrongScope.issues.contains { $0.code == .wrongScope })
    }

    func testOwnerChangeRequestBindsM01OwnerAndValidatedRevision() throws {
        let fixture = try SchemaFixture()
        let validation = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-042", value: .boolean(false))
        ])
        let proposedID = try XCTUnwrap(validation.proposedSnapshotID)
        let descriptor = try XCTUnwrap(fixture.schema.registry.descriptor(for: validation.normalizedChanges[0].identity.id))
        let request = try ConfigurationOwnerChangeRequest(
            idempotencyKey: SchemaFixture.uuid(9),
            owner: .application,
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            targetSnapshotID: proposedID,
            context: fixture.context(configurationRevision: fixture.current.revision),
            changes: validation.normalizedChanges,
            effects: [descriptor.definition.effect],
            transitions: [descriptor.definition.transition]
        )
        XCTAssertEqual(request.owner, .application)
        XCTAssertEqual(request.scope, fixture.scope)
        XCTAssertEqual(request.baseSnapshotID, fixture.current.id)
        XCTAssertEqual(request.targetSnapshotID.revision.rawValue, fixture.current.revision.rawValue + 1)
        XCTAssertEqual(request.effects, [.applyLive])
        XCTAssertEqual(request.transitions, [.reprobe])
        XCTAssertEqual(request.changes.first?.identity.id.rawValue, "SET-042")
    }

    func testLaunchStateMigrationUsesExactOwnerKeysAndPreservesUnknownKeysUnconsumed() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [
            try M01LegacySettingEntry(key: "firstLaunch", value: SettingValue(date: date)),
            try M01LegacySettingEntry(key: "hasCompletedOnboarding", value: SettingValue(boolean: true)),
            try M01LegacySettingEntry(key: "unrelated", value: try SettingValue(string: "not-copied"))
        ]
        let migrated = try M01Settings.migrateLaunchState(entries, sourceSchema: .unversionedUserDefaults)
        XCTAssertEqual(migrated.schemaVersion, 1)
        XCTAssertEqual(migrated.state.firstLaunch, date)
        XCTAssertTrue(migrated.state.hasCompletedOnboarding)
        XCTAssertEqual(migrated.unconsumedLegacyKeys, ["unrelated"])
        XCTAssertEqual(migrated, try M01Settings.migrateLaunchState(entries, sourceSchema: .unversionedUserDefaults))

        let roundTrip = try JSONDecoder().decode(M01LaunchState.self, from: JSONEncoder().encode(migrated.state))
        XCTAssertEqual(roundTrip, migrated.state)

        let defaults = try M01Settings.migrateLaunchState([], sourceSchema: .version(1))
        XCTAssertNil(defaults.state.firstLaunch)
        XCTAssertFalse(defaults.state.hasCompletedOnboarding)
    }

    func testLaunchMigrationRejectsMalformedDuplicatesAndUnsupportedVersions() throws {
        XCTAssertThrowsError(try M01Settings.migrateLaunchState(
            [try M01LegacySettingEntry(key: "firstLaunch", value: SettingValue(boolean: true))],
            sourceSchema: .unversionedUserDefaults
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try M01Settings.migrateLaunchState([
            try M01LegacySettingEntry(key: "firstLaunch", value: SettingValue(boolean: true)),
            try M01LegacySettingEntry(key: "FIRSTLAUNCH", value: SettingValue(boolean: false))
        ], sourceSchema: .unversionedUserDefaults))
        XCTAssertThrowsError(try M01Settings.migrateLaunchState([], sourceSchema: .version(2))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let oversized = try (0..<257).map {
            try M01LegacySettingEntry(key: "unknown-\($0)", value: SettingValue(boolean: false))
        }
        XCTAssertThrowsError(try M01Settings.migrateLaunchState(oversized, sourceSchema: .unversionedUserDefaults))
        XCTAssertThrowsError(try M01LaunchState(firstLaunch: Date(timeIntervalSince1970: .infinity), hasCompletedOnboarding: false))
    }

    func testAlternateIconSelectionIsOSOwnedAndBoundToCurrentBuildAssets() throws {
        XCTAssertNil(try M01Settings.alternateIconSelection(name: nil, bundledAlternateIconNames: []).name)
        XCTAssertEqual(
            try M01Settings.alternateIconSelection(name: "Dark", bundledAlternateIconNames: ["Dark"]).name,
            "Dark"
        )
        XCTAssertThrowsError(try M01Settings.alternateIconSelection(name: "Missing", bundledAlternateIconNames: ["Dark"]))
        XCTAssertThrowsError(try M01Settings.alternateIconSelection(name: "Dark", bundledAlternateIconNames: ["Dark", "Dark"]))
        XCTAssertThrowsError(try M01Settings.alternateIconSelection(name: "Bad Name", bundledAlternateIconNames: ["Bad Name"]))
        XCTAssertThrowsError(try M01Settings.alternateIconSelection(
            name: nil,
            bundledAlternateIconNames: Array(repeating: "Icon", count: 65)
        ))
    }

    func testExpiredAndCancelledCandidatesRetainLastGoodSnapshot() async throws {
        let fixture = try SchemaFixture()
        XCTAssertThrowsError(try fixture.validate(
            entries: [SettingCandidateEntry(identifier: "SET-040", value: .boolean(false))],
            deadline: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertTrue(fixture.current.settings.isEmpty)

        let schema = fixture.schema
        let candidate = try fixture.candidate(
            entries: [SettingCandidateEntry(identifier: "SET-040", value: .boolean(false))]
        )
        let task = Task {
            try schema.validate(candidate, against: fixture.current, currentGenerations: fixture.generations, at: fixture.now)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
        XCTAssertTrue(fixture.current.settings.isEmpty)
    }

    func testValuesAndDiagnosticsAreSendableAndRedacted() throws {
        requireSendable(M01ThemeHex.self)
        requireSendable(M01LegacySettingEntry.self)
        requireSendable(M01LaunchState.self)
        requireSendable(M01LaunchStateMigration.self)
        requireSendable(M01AlternateIconSelection.self)
        requireSendable(SettingValueConstraint.self)

        let hex = try M01ThemeHex("ABCDEF")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let state = try M01LaunchState(firstLaunch: date, hasCompletedOnboarding: true)
        let unknown = try M01LegacySettingEntry(key: "private-looking-key", value: try SettingValue(string: "synthetic-secret"))
        let migration = try M01Settings.migrateLaunchState([unknown], sourceSchema: .unversionedUserDefaults)
        for description in [String(describing: hex), String(reflecting: hex), String(describing: state),
                            String(reflecting: state), String(describing: unknown), String(reflecting: unknown),
                            String(describing: migration), String(reflecting: migration)] {
            XCTAssertFalse(description.contains("ABCDEF"))
            XCTAssertFalse(description.contains("synthetic-secret"))
        }
    }

    private func descriptor(_ id: String) throws -> SettingDescriptor {
        try XCTUnwrap(M01Settings.configurationDescriptors().first { $0.id.rawValue == id })
    }
}

private struct SchemaFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let scope: SettingScope
    let generations: ContextGenerations
    let current: ConfigSnapshot
    let schema: SettingSchema

    init(device: Bool = false) throws {
        if device {
            scope = try SettingScope(
                installationID: InstallationID(rawValue: Self.uuid(1)),
                deviceID: DeviceID(rawValue: Self.uuid(2))
            )
            generations = ContextGenerations(device: DeviceGeneration(rawValue: 3))
        } else {
            scope = try SettingScope(installationID: InstallationID(rawValue: Self.uuid(1)))
            generations = ContextGenerations()
        }
        let snapshotID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 7)
        )
        current = try ConfigSnapshot(id: snapshotID, scope: scope, settings: [])
        schema = try SettingSchema(registry: M01Settings.configurationRegistry())
    }

    func context(configurationRevision: ConfigurationRevision? = nil, deadline: Date? = nil) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: configurationRevision ?? current.revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
    }

    func candidate(
        entries: [SettingCandidateEntry],
        baseRevision: UInt64? = nil,
        deadline: Date? = nil
    ) throws -> ConfigurationCandidate {
        let baseID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: baseRevision ?? current.revision.rawValue)
        )
        return try ConfigurationCandidate(
            scope: scope,
            baseSnapshotID: baseID,
            context: context(configurationRevision: baseID.revision, deadline: deadline),
            entries: entries
        )
    }

    func validate(
        entries: [SettingCandidateEntry],
        baseRevision: UInt64? = nil,
        deadline: Date? = nil
    ) throws -> SettingSchemaValidation {
        try schema.validate(
            candidate(entries: entries, baseRevision: baseRevision, deadline: deadline),
            against: current,
            expectedRevision: baseRevision,
            currentGenerations: generations,
            at: now
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private func globalScope() throws -> SettingScope {
    try SettingScope(installationID: InstallationID(rawValue: SchemaFixture.uuid(1)))
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
