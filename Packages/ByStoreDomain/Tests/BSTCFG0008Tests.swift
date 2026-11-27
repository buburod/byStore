import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0008Tests: XCTestCase {
    func testRegistryMatchesAllNineGlobalM14CrosswalkLeaves() throws {
        let fixture = try M14SettingsFixture()
        let descriptors = try M14Settings.configurationDescriptors()
        let registry = try M14Settings.configurationRegistry()
        XCTAssertEqual(registry.descriptors, descriptors.sorted { $0.id.rawValue < $1.id.rawValue })
        XCTAssertEqual(Set(descriptors.map { $0.id.rawValue }), Set(M14SettingsFixture.settingIDs))

        for descriptor in descriptors {
            XCTAssertEqual(descriptor.businessOwner, .background, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.writer, .configuration, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.scopes, [.global], descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.acceptedOverride, .absent, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.defaultOrigin, descriptor.upstreamDefault == .absent ? nil : .upstream)
            XCTAssertTrue(descriptor.definition.requiresExplicitAuthorization, descriptor.id.rawValue)
        }

        let expectedEffects: [String: ConfigurationEffect] = [
            "SET-021": .applyLive,
            "SET-022": .restartOwnerService,
            "SET-023": .restartOwnerService,
            "SET-034": .nextOperation,
            "SET-046": .restartOwnerService,
            "SET-047": .restartOwnerService,
            "SET-093": .restartOwnerService,
            "SET-101": .restartOwnerService,
            "SET-102": .restartOwnerService
        ]
        for descriptor in descriptors {
            XCTAssertEqual(descriptor.definition.effect, expectedEffects[descriptor.id.rawValue])
            XCTAssertEqual(descriptor.definition.transition, .none)
        }

        XCTAssertEqual(fixture.schema.version, SettingSchema.v1Version)
        XCTAssertEqual(try SettingID(M14Settings.backgroundServiceModeSettingID).rawValue, "SET-023")
    }

    func testAbsentRowsResolveSourceDefaultsAndKeepOptionalDelaysAbsent() throws {
        let fixture = try M14SettingsFixture()
        let current = try fixture.snapshot(revision: 12)
        let candidate = try fixture.candidate(against: current, entries: [])
        let result = try fixture.schema.validate(
            candidate,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        let projection = try M14BackgroundConfiguration(
            snapshot: try XCTUnwrap(result.proposedSnapshot),
            expectedScope: fixture.globalScope
        )
        XCTAssertEqual(projection.scope, fixture.globalScope)
        XCTAssertEqual(projection.revision.rawValue, 13)
        XCTAssertTrue(projection.isBackgroundRefreshEnabled)
        XCTAssertTrue(projection.isBackgroundServiceEnabled)
        XCTAssertEqual(projection.backgroundServiceMode, .audio)
        XCTAssertTrue(projection.isIdleTimeoutDisableEnabled)
        XCTAssertEqual(projection.turnOffDataShortcutName.value, M14Settings.defaultTurnOffDataShortcutName)
        XCTAssertEqual(projection.turnOnDataShortcutName.value, M14Settings.defaultTurnOnDataShortcutName)
        XCTAssertFalse(projection.isCellularRefreshEnabled)
        XCTAssertNil(projection.turnOffDataBaseDelayOverride)
        XCTAssertNil(projection.turnOnDataBaseDelayOverride)
        XCTAssertEqual(projection.effectiveTurnOffDataBaseDelay, 1.0)
        XCTAssertEqual(projection.effectiveTurnOnDataBaseDelay, 1.0)

        let defaultedDescriptors = try M14Settings.configurationDescriptors().filter {
            $0.upstreamDefault != .absent
        }
        XCTAssertTrue(defaultedDescriptors.allSatisfy { $0.defaultOrigin == .upstream })
        XCTAssertTrue(current.settings.isEmpty, "Pure validation must leave the current snapshot untouched.")
    }

    func testAliasesNormalizeToCanonicalRowsAndProjectTypedValues() throws {
        let fixture = try M14SettingsFixture()
        let current = try fixture.snapshot(revision: 4)
        let entries = [
            try SettingCandidateEntry(identifier: "isBackgroundRefreshEnabled", value: .boolean(false)),
            try SettingCandidateEntry(identifier: "isBackgroundServiceEnabled", value: .boolean(false)),
            try SettingCandidateEntry(identifier: "backgroundServiceMode", value: .string("location")),
            try SettingCandidateEntry(identifier: "isIdleTimeoutDisableEnabled", value: .boolean(false)),
            try SettingCandidateEntry(identifier: "turnOffDataShortcutName", value: .string("  Custom/Off: Data  ")),
            try SettingCandidateEntry(identifier: "turnOnDataShortcutName", value: .string("   ")),
            try SettingCandidateEntry(identifier: "isCellularRefreshEnabled", value: .boolean(true)),
            try SettingCandidateEntry(identifier: "turnOffDataBaseDelayOverride", value: .decimal(-0.5)),
            try SettingCandidateEntry(identifier: "turnOnDataBaseDelayOverride", value: .decimal(2.5))
        ]
        let result = try fixture.schema.validate(
            fixture.candidate(against: current, entries: entries),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(Set(result.proposedSnapshot?.settings.map { $0.identity.id.rawValue } ?? []), Set(M14SettingsFixture.settingIDs))
        XCTAssertEqual(Set(result.normalizedChanges.map { $0.identity.id.rawValue }), Set(M14SettingsFixture.settingIDs))
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-046"))?.value.stringValue, "CustomOff Data")
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-047"))?.value.stringValue, "TurnOnData")
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-101"))?.value.decimalValue, 0)

        let projection = try M14BackgroundConfiguration(
            snapshot: try XCTUnwrap(result.proposedSnapshot),
            expectedScope: fixture.globalScope,
            expectedRevision: result.proposedSnapshotID?.revision
        )
        XCTAssertFalse(projection.isBackgroundRefreshEnabled)
        XCTAssertFalse(projection.isBackgroundServiceEnabled)
        XCTAssertEqual(projection.backgroundServiceMode, .location)
        XCTAssertFalse(projection.isIdleTimeoutDisableEnabled)
        XCTAssertEqual(projection.turnOffDataShortcutName.value, "CustomOff Data")
        XCTAssertEqual(projection.turnOnDataShortcutName.value, "TurnOnData")
        XCTAssertTrue(projection.isCellularRefreshEnabled)
        XCTAssertEqual(projection.turnOffDataBaseDelayOverride, 0)
        XCTAssertEqual(projection.turnOnDataBaseDelayOverride, 2.5)
        XCTAssertEqual(projection.revision, result.proposedSnapshotID?.revision)
    }

    func testShortcutNormalizationTrimsSanitizesTruncatesAndFallsBackToDeclaredDefault() throws {
        let fixture = try M14SettingsFixture()
        let descriptors = try M14Settings.configurationDescriptors()
        let off = try XCTUnwrap(descriptors.first { $0.id.rawValue == "SET-046" })
        let on = try XCTUnwrap(descriptors.first { $0.id.rawValue == "SET-047" })

        XCTAssertEqual(try off.normalizedValue(SettingValue(string: " /A:B/ ")).stringValue, "AB")
        XCTAssertEqual(try off.normalizedValue(SettingValue(string: String(repeating: "x", count: 101))).stringValue?.count, 100)
        XCTAssertEqual(try off.normalizedValue(SettingValue(string: "  ")).stringValue, "TurnOffData")
        XCTAssertEqual(try on.normalizedValue(SettingValue(string: "  ")).stringValue, "TurnOnData")

        // Query punctuation is part of the name value. The pinned owner uses URLComponents and a
        // URLQueryItem, so these characters remain one encoded query value rather than a URL,
        // path, command, or additional query parameter.
        let queryName = "Cellular ?mode=off&next=%23"
        let normalizedQueryName = try XCTUnwrap(
            off.normalizedValue(SettingValue(string: queryName)).stringValue
        )
        var shortcutURL = URLComponents()
        shortcutURL.scheme = "shortcuts"
        shortcutURL.host = "run-shortcut"
        shortcutURL.queryItems = [URLQueryItem(name: "name", value: normalizedQueryName)]
        let encodedShortcutURL = try XCTUnwrap(shortcutURL.url)
        let decodedQueryItems = try XCTUnwrap(
            URLComponents(url: encodedShortcutURL, resolvingAgainstBaseURL: false)?.queryItems
        )
        XCTAssertEqual(decodedQueryItems, [URLQueryItem(name: "name", value: queryName)])

        let current = try fixture.snapshot(revision: 6)
        let oversized = try fixture.candidate(against: current, entries: [
            SettingCandidateEntry(identifier: "SET-046", value: .string(String(repeating: "z", count: SettingValue.maximumStringBytes + 1)))
        ])
        let rejected = try fixture.schema.validate(
            oversized,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(rejected.isValid)
        XCTAssertNil(rejected.proposedSnapshot)
        XCTAssertEqual(current.revision.rawValue, 6)
    }

    func testDelayOverridesAreOptionalFiniteNonnegativeAndNanosecondBounded() throws {
        let descriptors = try M14Settings.configurationDescriptors()
        let turnOff = try XCTUnwrap(descriptors.first { $0.id.rawValue == "SET-101" })
        let maximum = SettingValueConstraint.maximumCellularShortcutDelaySeconds

        XCTAssertEqual(turnOff.valueKind, .decimal)
        XCTAssertEqual(turnOff.upstreamDefault, .absent)
        XCTAssertEqual(try turnOff.normalizedValue(SettingValue(decimal: 0)).decimalValue, 0)
        // SET-101/102 and the pinned M14 getter/setter normalize negatives with max(0, value).
        XCTAssertEqual(try turnOff.normalizedValue(SettingValue(decimal: -4)).decimalValue, 0)
        XCTAssertEqual(try turnOff.normalizedValue(SettingValue(decimal: maximum)).decimalValue, maximum)
        XCTAssertThrowsError(try turnOff.normalizedValue(SettingValue(decimal: maximum.nextUp))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try turnOff.normalizedValue(SettingValue(decimal: maximum + 1))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let maximumNanoseconds = maximum * 1_000_000_000
        XCTAssertTrue(maximumNanoseconds.isFinite)
        XCTAssertLessThan(maximumNanoseconds, Double(UInt64.max))
        XCTAssertLessThan(UInt64(maximumNanoseconds), UInt64.max)
        for nonFinite in [Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertThrowsError(try SettingValue(decimal: nonFinite))
        }
        XCTAssertThrowsError(try turnOff.normalizedValue(SettingValue(boolean: true))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testUnknownDuplicateConflictingAliasesWrongTypeAndUnsupportedModeRejectAtomically() throws {
        let fixture = try M14SettingsFixture()
        let current = try fixture.snapshot(revision: 8, values: [
            "SET-021": SettingValue(boolean: false),
            "SET-046": SettingValue(string: "LastGood")
        ])
        let candidates: [[SettingCandidateEntry]] = [
            [try SettingCandidateEntry(identifier: "SET-021", value: .string("true"))],
            [try SettingCandidateEntry(identifier: "SET-999", value: .boolean(true))],
            [
                try SettingCandidateEntry(identifier: "SET-021", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "SET-021", value: .boolean(false))
            ],
            [
                try SettingCandidateEntry(identifier: "SET-021", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "isBackgroundRefreshEnabled", value: .boolean(false))
            ],
            [try SettingCandidateEntry(identifier: "backgroundServiceMode", value: .string("unknown"))],
            [try SettingCandidateEntry(identifier: "turnOffDataBaseDelayOverride", value: .decimal(SettingValueConstraint.maximumCellularShortcutDelaySeconds + 1))]
        ]

        for entries in candidates {
            let result = try fixture.schema.validate(
                fixture.candidate(against: current, entries: entries),
                against: current,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
            XCTAssertFalse(result.isValid)
            XCTAssertNil(result.proposedSnapshot)
            XCTAssertTrue(result.normalizedChanges.isEmpty)
            XCTAssertEqual(current.revision.rawValue, 8)
            XCTAssertEqual(current.setting(try SettingID("SET-021"))?.value.booleanValue, false)
            XCTAssertEqual(current.setting(try SettingID("SET-046"))?.value.stringValue, "LastGood")
        }
    }

    func testScopeRevisionAndGenerationBindingsRejectStaleOrForeignConfiguration() throws {
        let fixture = try M14SettingsFixture()
        let snapshot = try fixture.snapshot(revision: 9)
        XCTAssertThrowsError(try M14BackgroundConfiguration(
            snapshot: snapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 8)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let foreign = try M14SettingsFixture(installation: 2)
        XCTAssertThrowsError(try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: foreign.globalScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: fixture.deviceScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let deviceSnapshot = try fixture.snapshot(revision: 3, scope: fixture.deviceScope)
        let deviceGeneration = DeviceGeneration(rawValue: 2)
        let deviceContext = try fixture.context(
            scope: fixture.deviceScope,
            revision: deviceSnapshot.revision,
            generations: ContextGenerations(device: deviceGeneration)
        )
        let deviceCandidate = try ConfigurationCandidate(
            scope: fixture.deviceScope,
            baseSnapshotID: deviceSnapshot.id,
            context: deviceContext,
            entries: [try SettingCandidateEntry(identifier: "SET-021", value: .boolean(false))]
        )
        XCTAssertThrowsError(try fixture.schema.validate(
            deviceCandidate,
            against: deviceSnapshot,
            currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 3)),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongScope = try fixture.schema.validate(
            deviceCandidate,
            against: deviceSnapshot,
            currentGenerations: ContextGenerations(device: deviceGeneration),
            at: fixture.now
        )
        XCTAssertFalse(wrongScope.isValid)
        XCTAssertTrue(wrongScope.issues.contains { $0.code == .wrongScope })
        XCTAssertNil(wrongScope.proposedSnapshot)
    }

    func testGlobalPreferencesDoNotReplaceOperationGenerationAndServiceCapabilityChecks() throws {
        let fixture = try M14SettingsFixture()
        let snapshot = try fixture.snapshot(revision: 15)
        let preferences = try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: fixture.globalScope)
        XCTAssertTrue(preferences.isBackgroundServiceEnabled)

        let deviceGeneration = DeviceGeneration(rawValue: 4)
        let generations = ContextGenerations(device: deviceGeneration)
        let serviceGeneration = ServiceGeneration(rawValue: 9)
        let now = MonotonicInstant(uptimeNanoseconds: 100)
        let policy = try KeepalivePolicy(
            scope: fixture.deviceScope.identity,
            generations: generations,
            configurationRevision: preferences.revision,
            serviceGeneration: serviceGeneration,
            deadline: MonotonicDeadline(instant: try now.advanced(byNanoseconds: 1_000)),
            lifecycle: .active,
            desiredServices: [],
            permittedServices: [],
            qualifiedServices: []
        )
        XCTAssertNoThrow(try policy.validate(
            currentScope: fixture.deviceScope.identity,
            currentGenerations: generations,
            currentConfigurationRevision: preferences.revision,
            currentServiceGeneration: serviceGeneration,
            at: now
        ))
        XCTAssertThrowsError(try policy.validate(
            currentScope: fixture.deviceScope.identity,
            currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 5)),
            currentConfigurationRevision: preferences.revision,
            currentServiceGeneration: serviceGeneration,
            at: now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testExpiryAndCancellationUseTypedFailures() async throws {
        let fixture = try M14SettingsFixture()
        let current = try fixture.snapshot(revision: 2)
        let expired = try fixture.candidate(
            against: current,
            entries: [try SettingCandidateEntry(identifier: "SET-021", value: .boolean(false))],
            deadline: fixture.now.addingTimeInterval(-1)
        )
        XCTAssertThrowsError(try fixture.schema.validate(
            expired,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let schema = fixture.schema
        let candidate = try fixture.candidate(against: current, entries: [])
        let generations = fixture.generations
        let now = fixture.now
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try schema.validate(candidate, against: current, currentGenerations: generations, at: now)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled M14 configuration candidate must not produce an accepted result.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testEffectsAreExactM02ChangePlanMetadataAndNoPlatformEffectIsInvented() throws {
        let fixture = try M14SettingsFixture()
        let descriptors = try M14Settings.configurationDescriptors()
        let definitions = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0.definition) })
        let current = try fixture.snapshot(revision: 20)

        for descriptor in descriptors {
            let value: SettingValue
            switch descriptor.id.rawValue {
            case "SET-046": value = try SettingValue(string: "TurnOffDataCustom")
            case "SET-047": value = try SettingValue(string: "TurnOnDataCustom")
            case "SET-093": value = SettingValue(boolean: true)
            default: value = try fixture.validValue(for: descriptor.id.rawValue)
            }
            let identity = SettingIdentity(id: descriptor.id, scope: fixture.globalScope)
            let draft = try ConfigDraft(
                scope: fixture.globalScope,
                baseSnapshotID: current.id,
                context: fixture.context(scope: fixture.globalScope, revision: current.revision, generations: fixture.generations),
                changes: [.set(value, for: identity)]
            )
            let validation = try draft.validate(
                against: current,
                definitions: definitions,
                expectedRevision: current.revision.rawValue,
                currentGenerations: fixture.generations,
                at: fixture.now
            )

            XCTAssertTrue(validation.isValid, descriptor.id.rawValue)
            XCTAssertEqual(validation.effectiveChangeIDs, [descriptor.id], descriptor.id.rawValue)
            XCTAssertEqual(validation.affectedOwners, [.background], descriptor.id.rawValue)
            XCTAssertEqual(validation.effects, [descriptor.definition.effect], descriptor.id.rawValue)
            XCTAssertEqual(validation.transitions, [.none], descriptor.id.rawValue)
            XCTAssertTrue(validation.requiresExplicitAuthorization, descriptor.id.rawValue)
        }

        for identifier in ["SET-046", "SET-047", "SET-093"] {
            let descriptor = try XCTUnwrap(descriptors.first { $0.id.rawValue == identifier })
            guard case .value(let defaultValue) = descriptor.definition.defaultValue else {
                XCTFail("Expected a source default for \(identifier).")
                continue
            }
            let identity = SettingIdentity(id: descriptor.id, scope: fixture.globalScope)
            let noOp = try ConfigDraft(
                scope: fixture.globalScope,
                baseSnapshotID: current.id,
                context: fixture.context(scope: fixture.globalScope, revision: current.revision, generations: fixture.generations),
                changes: [.set(defaultValue, for: identity)]
            )
            let noOpValidation = try noOp.validate(
                against: current,
                definitions: definitions,
                expectedRevision: current.revision.rawValue,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
            XCTAssertTrue(noOpValidation.isValid, identifier)
            XCTAssertTrue(noOpValidation.effectiveChangeIDs.isEmpty, identifier)
            XCTAssertTrue(noOpValidation.affectedOwners.isEmpty, identifier)
            XCTAssertTrue(noOpValidation.effects.isEmpty, identifier)
            XCTAssertTrue(noOpValidation.transitions.isEmpty, identifier)
            XCTAssertEqual(noOpValidation.proposedSnapshotID?.revision.rawValue, current.revision.rawValue + 1, identifier)
        }

        let cellular = try XCTUnwrap(descriptors.first { $0.id.rawValue == "SET-093" })
        XCTAssertEqual(cellular.definition.effect, .restartOwnerService)
        XCTAssertEqual(cellular.definition.transition, .none)
        XCTAssertTrue(cellular.definition.requiresExplicitAuthorization)
    }

    func testProjectionRejectsCorruptOwnerTypeAndNoncanonicalStoredRows() throws {
        let fixture = try M14SettingsFixture()
        let wrongOwner = try fixture.snapshot(revision: 1, values: ["SET-021": SettingValue(boolean: false)], owner: .configuration)
        XCTAssertThrowsError(try M14BackgroundConfiguration(snapshot: wrongOwner, expectedScope: fixture.globalScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongType = try fixture.snapshot(revision: 1, values: ["SET-021": SettingValue(string: "false")])
        XCTAssertThrowsError(try M14BackgroundConfiguration(snapshot: wrongType, expectedScope: fixture.globalScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let unsupported = try fixture.snapshot(revision: 1, values: ["SET-023": SettingValue(string: "remote")])
        XCTAssertThrowsError(try M14BackgroundConfiguration(snapshot: unsupported, expectedScope: fixture.globalScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testDiagnosticsRedactShortcutValuesAndTypesRemainSendable() throws {
        let fixture = try M14SettingsFixture()
        let current = try fixture.snapshot(revision: 2)
        let secretLikeName = "Private Shortcut Name 9981"
        let result = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try SettingCandidateEntry(identifier: "SET-046", value: .string(secretLikeName))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        let projection = try M14BackgroundConfiguration(
            snapshot: try XCTUnwrap(result.proposedSnapshot),
            expectedScope: fixture.globalScope
        )
        let name = try XCTUnwrap(result.proposedSnapshot?.setting(try SettingID("SET-046"))?.value.stringValue)
        let diagnostics = [
            String(describing: projection),
            String(reflecting: projection),
            String(describing: projection.turnOffDataShortcutName),
            String(reflecting: projection.turnOffDataShortcutName),
            String(describing: result),
            String(reflecting: result.diff),
            String(describing: result.proposedSnapshot as Any)
        ]
        XCTAssertTrue(name.contains(secretLikeName))
        XCTAssertTrue(diagnostics.allSatisfy { !$0.contains(secretLikeName) })

        requireSendable(M14BackgroundServiceMode.self)
        requireSendable(M14ShortcutName.self)
        requireSendable(M14BackgroundConfiguration.self)
        requireSendable(SettingDescriptorRegistry.self)
        requireSendable(SettingSchema.self)
    }
}

private struct M14SettingsFixture {
    static let settingIDs = ["SET-021", "SET-022", "SET-023", "SET-034", "SET-046", "SET-047", "SET-093", "SET-101", "SET-102"]

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let installationID: InstallationID
    let globalScope: SettingScope
    let deviceScope: SettingScope
    let generations = ContextGenerations()
    let schema: SettingSchema

    init(installation: UInt8 = 1) throws {
        installationID = InstallationID(rawValue: Self.uuid(installation))
        globalScope = try SettingScope(installationID: installationID)
        deviceScope = try SettingScope(
            installationID: installationID,
            deviceID: DeviceID(rawValue: Self.uuid(installation &+ 10))
        )
        schema = try M14Settings.configurationSchema()
    }

    func snapshot(
        revision: UInt64,
        scope: SettingScope? = nil,
        values: [String: SettingValue] = [:],
        owner: ConfigurationModule = .background
    ) throws -> ConfigSnapshot {
        let selectedScope = scope ?? globalScope
        let settings = try values.keys.sorted().map { rawID in
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID(rawID), scope: selectedScope),
                value: values[rawID]!,
                businessOwner: owner
            )
        }
        return try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: selectedScope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: selectedScope,
            settings: settings
        )
    }

    func context(
        scope: SettingScope,
        revision: ConfigurationRevision,
        generations: ContextGenerations,
        deadline: Date? = nil
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(70)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
    }

    func candidate(
        against snapshot: ConfigSnapshot,
        entries: [SettingCandidateEntry],
        deadline: Date? = nil
    ) throws -> ConfigurationCandidate {
        try ConfigurationCandidate(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: context(scope: snapshot.scope, revision: snapshot.revision, generations: generations, deadline: deadline),
            entries: entries
        )
    }

    func validValue(for id: String) throws -> SettingValue {
        switch id {
        case "SET-021", "SET-022", "SET-034", "SET-093": return SettingValue(boolean: false)
        case "SET-023": return try SettingValue(string: "location")
        case "SET-046": return try SettingValue(string: "TurnOffData")
        case "SET-047": return try SettingValue(string: "TurnOnData")
        case "SET-101", "SET-102": return try SettingValue(decimal: 1.5)
        default: throw M14SettingsFixtureError.unknownSetting
        }
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private enum M14SettingsFixtureError: Error {
    case unknownSetting
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
