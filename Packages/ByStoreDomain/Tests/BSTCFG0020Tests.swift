import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0020Tests: XCTestCase {
    func testAllTenDescriptorsMatchTheAccountScopedM03Crosswalk() throws {
        let expected: [(String, String, String)] = [
            ("SET-115", "grandSlam.service", "iCloud"),
            ("SET-116", "grandSlam.headerVersion", "1.0.1"),
            ("SET-117", "grandSlam.authApp", "com.apple.gs.xcode.auth"),
            ("SET-118", "grandSlam.userAgent", "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.dt.Xcode/26.0)"),
            ("SET-119", "appleAuth.appIDKey", "ba2ec180e6ca6e6c6a542255453b24d6e6e5b2be0cc48bc1b0d8ad64cfe0228f"),
            ("SET-120", "appleAuth.userAgent", "AuthKit/1 (Macintosh; OS X 26.6)"),
            ("SET-121", "developerServices.clientID", "XABBG36SBA"),
            ("SET-122", "developerServices.protocolVersion", "QH65B2"),
            ("SET-123", "developerServices.servicesProtocolVersion", "v1"),
            ("SET-124", "developerServices.userAgent", "Xcode")
        ]
        let descriptors = try AppleheadersSettings.configurationDescriptors()
        XCTAssertEqual(descriptors.map { $0.id.rawValue }, expected.map { $0.0 })

        for (descriptor, row) in zip(descriptors, expected) {
            XCTAssertEqual(descriptor.aliases, [row.1])
            XCTAssertEqual(descriptor.valueKind, .string)
            XCTAssertEqual(descriptor.upstreamDefault, .value(try SettingValue(string: row.2)))
            XCTAssertEqual(descriptor.acceptedOverride, .absent)
            XCTAssertEqual(descriptor.defaultOrigin, .upstream)
            XCTAssertNil(descriptor.definition.allowedValues)
            XCTAssertEqual(descriptor.businessOwner, .accounts)
            XCTAssertEqual(descriptor.writer, .configuration)
            XCTAssertEqual(descriptor.scopes, [.account])
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping)
            XCTAssertEqual(descriptor.definition.effect, .invalidateGeneration)
            XCTAssertEqual(descriptor.definition.transition, .drain)
            XCTAssertTrue(descriptor.isSensitive)
            XCTAssertEqual(
                descriptor.valueConstraint,
                row.0 == "SET-119" ? .appleAppIDKey : .appleClientHeaderValue
            )
        }

        XCTAssertEqual(AppleheadersSettings.maximumHeaderValueBytes, SettingValue.maximumStringBytes)
    }

    func testActualM03RegistryComposesHeadersWithExistingAccountSetting() throws {
        let descriptors = try M03Settings.configurationDescriptors()
        let registry = try M03Settings.configurationRegistry()
        XCTAssertEqual(registry.descriptors, descriptors.sorted { $0.id.rawValue < $1.id.rawValue })
        XCTAssertEqual(Set(descriptors.map { $0.id.rawValue }),
                       Set(["SET-065"] + (115...124).map { "SET-\($0)" }))
        XCTAssertNotNil(registry.descriptor(for: try SettingID("SET-065")))
        for value in 115...124 {
            XCTAssertEqual(
                registry.descriptor(for: try SettingID("SET-\(value)"))?.businessOwner,
                .accounts
            )
        }
        XCTAssertNil(registry.descriptor(for: try SettingID("SET-003")))
    }

    func testAbsentValuesResolveToUpstreamDefaultsAndExplicitValuesRoundTrip() async throws {
        let fixture = try AppleheadersFixture()
        let initial = try fixture.validatedSnapshot(revision: 7, entries: [])
        let port = M03ConfigurationPortStub(snapshot: initial)
        let defaults = try await AppleheadersSettings.loadConfiguration(
            from: port,
            expectedScope: fixture.scope,
            expectedRevision: initial.revision
        )

        XCTAssertEqual(defaults.scope, fixture.scope)
        XCTAssertEqual(defaults.revision, initial.revision)
        XCTAssertEqual(defaults.grandSlamService.rawValue, "iCloud")
        XCTAssertEqual(defaults.grandSlamHeaderVersion.rawValue, "1.0.1")
        XCTAssertEqual(defaults.grandSlamAuthApp.rawValue, "com.apple.gs.xcode.auth")
        XCTAssertEqual(defaults.grandSlamUserAgent.rawValue, "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.dt.Xcode/26.0)")
        XCTAssertEqual(defaults.appleAuthAppIDKey.rawValue, "ba2ec180e6ca6e6c6a542255453b24d6e6e5b2be0cc48bc1b0d8ad64cfe0228f")
        XCTAssertEqual(defaults.appleAuthUserAgent.rawValue, "AuthKit/1 (Macintosh; OS X 26.6)")
        XCTAssertEqual(defaults.developerServicesClientID.rawValue, "XABBG36SBA")
        XCTAssertEqual(defaults.developerServicesProtocolVersion.rawValue, "QH65B2")
        XCTAssertEqual(defaults.developerServicesServicesProtocolVersion.rawValue, "v1")
        XCTAssertEqual(defaults.developerServicesUserAgent.rawValue, "Xcode")

        let explicitEntries = try (115...124).map { id in
            let value = id == 119 ? String(repeating: "a", count: 64) : "header-value-\(id)"
            return try SettingCandidateEntry(identifier: "SET-\(id)", value: .string(value))
        }
        let committedCandidate = try fixture.validate(initial: initial, entries: explicitEntries)
        XCTAssertTrue(committedCandidate.isValid)
        let explicitSnapshot = try XCTUnwrap(committedCandidate.proposedSnapshot)
        let explicitPort = M03ConfigurationPortStub(snapshot: explicitSnapshot)
        let explicit = try await AppleheadersSettings.loadConfiguration(
            from: explicitPort,
            expectedScope: fixture.scope,
            expectedRevision: explicitSnapshot.revision
        )
        XCTAssertEqual(explicit.grandSlamService.rawValue, "header-value-115")
        XCTAssertEqual(explicit.appleAuthAppIDKey.rawValue, String(repeating: "a", count: 64))
        XCTAssertEqual(explicit.developerServicesUserAgent.rawValue, "header-value-124")
        XCTAssertNotEqual(defaults.revision, explicit.revision)
        XCTAssertEqual(defaults.grandSlamService.rawValue, "iCloud", "Earlier immutable projections keep their captured values.")
    }

    func testAppIDKeyRequiresExactly64ASCIIHexCharactersAndPreservesValidInput() throws {
        let fixture = try AppleheadersFixture()
        let current = try fixture.validatedSnapshot(revision: 7, entries: [])
        let accepted = [
            String(repeating: "a", count: 64),
            String(repeating: "B", count: 64),
            String(repeating: "aB09", count: 16)
        ]
        for raw in accepted {
            let result = try fixture.validate(initial: current, entries: [
                try SettingCandidateEntry(identifier: "SET-119", value: .string(raw))
            ])
            XCTAssertTrue(result.isValid)
            XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-119"))?.value.stringValue, raw)
        }

        for raw in [String(repeating: "a", count: 63), String(repeating: "a", count: 65),
                    String(repeating: "g", count: 64), String(repeating: "é", count: 32),
                    " " + String(repeating: "a", count: 63),
                    String(repeating: "a", count: 63) + " ",
                    String(repeating: "a", count: 31) + " " + String(repeating: "a", count: 32),
                    "0x" + String(repeating: "a", count: 62),
                    String(repeating: "a", count: 63) + "-",
                    String(repeating: "a", count: 63) + "\u{0131}"] {
            let result = try fixture.validate(initial: current, entries: [
                try SettingCandidateEntry(identifier: "SET-119", value: .string(raw))
            ])
            XCTAssertFalse(result.isValid)
            XCTAssertNil(result.proposedSnapshot)
            XCTAssertTrue(
                result.issues.contains { $0.settingID?.rawValue == "SET-119" && $0.code == .valueNotAllowed },
                "Invalid candidate should retain the typed SET-119 failure; value=\(String(reflecting: raw)), issues=\(result.issues.map { ($0.code.rawValue, $0.settingID?.rawValue ?? "") })."
            )
        }

        let controlValue = try fixture.schema.validate(
            try fixture.candidate(scope: fixture.scope, against: current, entries: [
                try SettingCandidateEntry(identifier: "SET-119", value: .string(String(repeating: "a", count: 63) + "\n"))
            ]),
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(controlValue.isValid)
        XCTAssertTrue(controlValue.issues.contains {
            $0.settingID?.rawValue == "SET-119" && $0.code == .wrongValueType
        }, "Control characters fail at SettingValue materialization before field constraint validation.")

        let genericHeader = try M03AppleheadersValue("ordinary-header-value")
        XCTAssertEqual(genericHeader.rawValue, "ordinary-header-value",
                       "The public DTO is a generic bounded header string, not a SET-119 validator.")
        XCTAssertThrowsError(try M03AppleheadersValue("\u{0007}")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testSET119SpecificRuleAlsoAppliesToMigrationSnapshotAndOwnerProjection() async throws {
        let fixture = try AppleheadersFixture()
        let invalid = "not-a-hex-key"
        let legacy = try M03AppleheadersLegacyEntry(
            key: "appleAuth.appIDKey",
            value: SettingValue(string: invalid)
        )
        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            [legacy], sourceSchema: .version(1), sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let badRow = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-119"), scope: fixture.scope),
            value: try SettingValue(string: invalid),
            businessOwner: .accounts
        )
        let malformedSnapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: fixture.scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 7)
            ),
            scope: fixture.scope,
            settings: [badRow]
        )
        XCTAssertTrue(fixture.schema.validateSnapshot(malformedSnapshot).contains {
            $0.settingID?.rawValue == "SET-119"
        })

        do {
            _ = try await AppleheadersSettings.loadConfiguration(
                from: M03ConfigurationPortStub(snapshot: malformedSnapshot),
                expectedScope: fixture.scope,
                expectedRevision: malformedSnapshot.revision
            )
            XCTFail("A generic DTO must not allow an invalid SET-119 row into the M03 projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
    }

    func testAliasesMigrateToCanonicalRowsAndMatchingProvenanceIsRequired() throws {
        let fixture = try AppleheadersFixture()
        let entries = [
            try M03AppleheadersLegacyEntry(key: "grandSlam.service", value: SettingValue(string: "iCloud")),
            try M03AppleheadersLegacyEntry(key: "appleAuth.userAgent", value: SettingValue(string: "custom-agent")),
            try M03AppleheadersLegacyEntry(key: "future.private.option", value: SettingValue(string: "opaque sentinel"))
        ]
        let migrated = try AppleheadersSettings.migrateConfiguration(
            entries,
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )
        XCTAssertEqual(migrated.scope, fixture.scope)
        XCTAssertEqual(migrated.schemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(migrated.settings.map { $0.identity.id.rawValue }, ["SET-115", "SET-120"])
        XCTAssertEqual(migrated.settings.map { $0.identity.scope }, [fixture.scope, fixture.scope])
        XCTAssertEqual(migrated.settings.map { $0.businessOwner }, [.accounts, .accounts])
        XCTAssertEqual(migrated.settings.map { $0.value.stringValue }, ["iCloud", "custom-agent"])
        XCTAssertEqual(migrated.unconsumedLegacyEntries.map(\.legacyKey), ["future.private.option"])
        XCTAssertEqual(migrated.unconsumedLegacyEntries.first?.value.stringValue, "opaque sentinel")

        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            entries,
            sourceSchema: .version(1),
            sourceScopeProvenance: nil,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let otherInstallation = try fixture.scopeFor(installation: 2)
        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            entries,
            sourceSchema: .version(1),
            sourceScopeProvenance: otherInstallation,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            entries,
            sourceSchema: .version(2),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testMigrationRejectsDuplicatesConflictsAndLowercasedCompatibilityKeyCollisions() throws {
        let fixture = try AppleheadersFixture()
        let conflictSets: [[M03AppleheadersLegacyEntry]] = [
            [
                try M03AppleheadersLegacyEntry(key: "grandSlam.service", value: SettingValue(string: "one")),
                try M03AppleheadersLegacyEntry(key: "grandSlam.service", value: SettingValue(string: "two"))
            ],
            [
                try M03AppleheadersLegacyEntry(key: "SET-115", value: SettingValue(string: "one")),
                try M03AppleheadersLegacyEntry(key: "grandSlam.service", value: SettingValue(string: "two"))
            ],
            [
                try M03AppleheadersLegacyEntry(key: "future.key", value: SettingValue(string: "one")),
                try M03AppleheadersLegacyEntry(key: "FUTURE.KEY", value: SettingValue(string: "two"))
            ],
            [try M03AppleheadersLegacyEntry(key: "grandSlam.service", value: SettingValue(boolean: true))],
            [try M03AppleheadersLegacyEntry(key: "appleAuth.appIDKey", value: SettingValue(string: "not-hex"))]
        ]

        for entries in conflictSets {
            XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
                entries,
                sourceSchema: .version(1),
                sourceScopeProvenance: fixture.scope,
                destinationScope: fixture.scope
            )) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }

        let caseVariant = try AppleheadersSettings.migrateConfiguration(
            [try M03AppleheadersLegacyEntry(key: "GrandSlam.Service", value: SettingValue(string: "unrecognized key"))],
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )
        XCTAssertTrue(caseVariant.settings.isEmpty)
        XCTAssertEqual(caseVariant.unconsumedLegacyEntries.map(\.legacyKey), ["GrandSlam.Service"])
    }

    func testCFGv1MigrationUsesExactRecognitionAndSnapshotKeyCollisionPolicy() throws {
        let fixture = try AppleheadersFixture()
        func migrate(_ keys: [(String, String)]) throws -> M03AppleheadersMigration {
            try AppleheadersSettings.migrateConfiguration(
                try keys.map { try M03AppleheadersLegacyEntry(key: $0.0, value: SettingValue(string: $0.1)) },
                sourceSchema: .version(1), sourceScopeProvenance: fixture.scope,
                destinationScope: fixture.scope
            )
        }

        let canonicalID = try migrate([("SET-115", "from-id")])
        XCTAssertEqual(canonicalID.settings.map { $0.identity.id.rawValue }, ["SET-115"])
        XCTAssertEqual(canonicalID.settings.first?.value.stringValue, "from-id")
        XCTAssertTrue(canonicalID.unconsumedLegacyEntries.isEmpty)

        for key in ["grandslam.service", "GRANDSlam.SERVICE", "GrandSlam.Service", "set-115"] {
            let result = try migrate([(key, "opaque")])
            XCTAssertTrue(result.settings.isEmpty, "Case variants are not recognized aliases or canonical IDs.")
            XCTAssertEqual(result.unconsumedLegacyEntries.map(\.legacyKey), [key])
            XCTAssertEqual(result.unconsumedLegacyEntries.first?.value.stringValue, "opaque")
        }

        let collidingPairs = [
            [("grandSlam.service", "one"), ("GRANDSlam.SERVICE", "two")],
            [("grandSlam.service", "one"), ("grandslam.service", "one")],
            [("SET-115", "one"), ("set-115", "one")],
            [("opaque.private", "one"), ("OPAQUE.PRIVATE", "one")],
            [("opaque.é", "one"), ("opaque.e\u{0301}", "one")]
        ]
        for pair in collidingPairs {
            for permutation in [pair, Array(pair.reversed())] {
                XCTAssertThrowsError(try migrate(permutation)) {
                    XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
                }
            }
        }

        let unknowns = try migrate([("opaque.unknown", "same"), ("other.unknown", "same")])
        XCTAssertEqual(unknowns.unconsumedLegacyEntries.map(\.legacyKey), ["opaque.unknown", "other.unknown"])
        XCTAssertEqual(unknowns.unconsumedLegacyEntries.map(\.value.stringValue), ["same", "same"])
    }

    func testMigrationRequiresAccountProvenanceEvenForOpaqueOnlyEntries() throws {
        let fixture = try AppleheadersFixture()
        let opaque = [try M03AppleheadersLegacyEntry(
            key: "opaque.private.option",
            value: SettingValue(string: "opaque")
        )]
        func assertRejected(_ provenance: SettingScope?, code: FailureCode, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
                opaque,
                sourceSchema: .version(1),
                sourceScopeProvenance: provenance,
                destinationScope: fixture.scope
            ), file: file, line: line) {
                XCTAssertEqual(($0 as? Failure)?.code, code, file: file, line: line)
            }
        }

        assertRejected(nil, code: .invalidInput)
        assertRejected(try fixture.scopeFor(account: false), code: .invalidInput)
        assertRejected(try fixture.scopeFor(installation: 3), code: .staleGeneration)
        let otherAccount = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(4))
        )
        assertRejected(otherAccount, code: .staleGeneration)
    }

    func testMigrationEnforcesMaximumCompatibilityEntryCount() throws {
        let fixture = try AppleheadersFixture()
        let limit = ConfigSnapshot.maximumCompatibilityEntries
        let entries = try (0..<limit).map { index in
            try M03AppleheadersLegacyEntry(
                key: String(format: "opaque.%03d", index),
                value: SettingValue(string: "v")
            )
        }
        let accepted = try AppleheadersSettings.migrateConfiguration(
            entries,
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )
        XCTAssertEqual(accepted.unconsumedLegacyEntries.count, limit)

        let overLimit = entries + [try M03AppleheadersLegacyEntry(
            key: "opaque.over-limit",
            value: SettingValue(string: "v")
        )]
        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            overLimit,
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testAllAppleheaderChangesProduceOneAccountDrainWithoutRestart() throws {
        let fixture = try AppleheadersFixture()
        let registry = try M03Settings.configurationRegistry()
        let definitions = Dictionary(uniqueKeysWithValues: registry.descriptors.map { ($0.id, $0.definition) })
        let initial = try fixture.validatedSnapshot(revision: 7, entries: [])
        let allChanges = try (115...124).map { rawID -> SettingChange in
            let value = rawID == 119 ? String(repeating: "aB09", count: 16) : "changed-\(rawID)"
            return .set(
                try SettingValue(string: value),
                for: SettingIdentity(id: try SettingID("SET-\(rawID)"), scope: fixture.scope)
            )
        }

        for changes in [Array(allChanges.prefix(1)), Array(allChanges.prefix(2)), allChanges] {
            let operation = OperationID(rawValue: Self.uuid(99))
            let context = try FrozenContext(
                operationID: operation,
                scope: fixture.scope.identity,
                configurationRevision: initial.revision,
                generations: fixture.generations,
                deadline: OperationDeadline(instant: fixture.now.addingTimeInterval(600)),
                interactionPolicy: .foreground
            )
            let draft = try ConfigDraft(
                scope: fixture.scope,
                baseSnapshotID: initial.id,
                context: context,
                changes: changes
            )
            let validation = try draft.validate(
                against: initial,
                definitions: definitions,
                expectedRevision: initial.revision.rawValue,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
            XCTAssertTrue(validation.isValid)
            XCTAssertEqual(validation.affectedOwners, [.accounts])
            XCTAssertEqual(validation.effects, [.invalidateGeneration])
            XCTAssertEqual(validation.transitions, [.drain])
            XCTAssertEqual(validation.proposedSnapshotID?.revision.rawValue, initial.revision.rawValue + 1)
        }
    }

    func testSameEffectiveAppleheadersValuesAdvanceRevisionWithoutOwnerEffects() throws {
        let fixture = try AppleheadersFixture()
        let registry = try M03Settings.configurationRegistry()
        let definitions = Dictionary(uniqueKeysWithValues: registry.descriptors.map { ($0.id, $0.definition) })
        let current = try fixture.validatedSnapshot(revision: 7, entries: [])
        let changes = try (115...124).map { rawID -> SettingChange in
            let settingID = try SettingID("SET-\(rawID)")
            let setting = try XCTUnwrap(current.setting(settingID))
            return .set(setting.value, for: setting.identity)
        }
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(98)),
            scope: fixture.scope.identity,
            configurationRevision: current.revision,
            generations: fixture.generations,
            deadline: OperationDeadline(instant: fixture.now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
        let draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: current.id,
            context: context,
            changes: changes
        )

        let validation = try draft.validate(
            against: current,
            definitions: definitions,
            expectedRevision: current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(validation.isValid)
        XCTAssertEqual(validation.changes.count, 10)
        XCTAssertTrue(validation.effectiveChangeIDs.isEmpty)
        XCTAssertEqual(validation.proposedSnapshotID?.revision.rawValue, current.revision.rawValue + 1)
        XCTAssertTrue(validation.affectedOwners.isEmpty)
        XCTAssertTrue(validation.effects.isEmpty)
        XCTAssertTrue(validation.transitions.isEmpty)

        let resetChanges = try (115...124).map { rawID -> SettingChange in
            let settingID = try SettingID("SET-\(rawID)")
            let setting = try XCTUnwrap(current.setting(settingID))
            return .reset(setting.identity)
        }
        let resetDraft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: current.id,
            context: context,
            changes: resetChanges
        )
        let resetValidation = try resetDraft.validate(
            against: current,
            definitions: definitions,
            expectedRevision: current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(resetValidation.isValid)
        XCTAssertTrue(resetValidation.effectiveChangeIDs.isEmpty)
        XCTAssertTrue(resetValidation.affectedOwners.isEmpty)
        XCTAssertTrue(resetValidation.effects.isEmpty)
        XCTAssertTrue(resetValidation.transitions.isEmpty)
        XCTAssertEqual(resetValidation.proposedSnapshotID?.revision.rawValue, current.revision.rawValue + 1)
    }

    func testMigrationIsDeterministicAndBoundsRetainedCompatibilityPayload() throws {
        let fixture = try AppleheadersFixture()
        let original = [
            try M03AppleheadersLegacyEntry(key: "developerServices.userAgent", value: SettingValue(string: "Xcode")),
            try M03AppleheadersLegacyEntry(key: "unknown.zeta", value: SettingValue(string: "z")),
            try M03AppleheadersLegacyEntry(key: "grandSlam.service", value: SettingValue(string: "iCloud")),
            try M03AppleheadersLegacyEntry(key: "unknown.alpha", value: SettingValue(string: "é"))
        ]
        let permutations = [
            original,
            Array(original.reversed()),
            [original[2], original[0], original[3], original[1]]
        ]
        let results = try permutations.map {
            try AppleheadersSettings.migrateConfiguration(
                $0,
                sourceSchema: .version(1),
                sourceScopeProvenance: fixture.scope,
                destinationScope: fixture.scope
            )
        }
        XCTAssertEqual(results[0], results[1])
        XCTAssertEqual(results[1], results[2])
        XCTAssertEqual(results[0].settings.map { $0.identity.id.rawValue }, ["SET-115", "SET-124"])
        XCTAssertEqual(results[0].unconsumedLegacyEntries.map(\.legacyKey), ["unknown.alpha", "unknown.zeta"])

        let exactBudgetEntries = try Self.compatibilityPayload(totalBytes: ConfigSnapshot.maximumCompatibilityBytes)
        let exact = try AppleheadersSettings.migrateConfiguration(
            exactBudgetEntries,
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, exactBudgetEntries.count)

        let overBudgetEntries = try Self.compatibilityPayload(totalBytes: ConfigSnapshot.maximumCompatibilityBytes + 1)
        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            overBudgetEntries,
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        XCTAssertThrowsError(try M03AppleheadersLegacyEntry(
            key: String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes + 1),
            value: SettingValue(string: "x")
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try SettingValue(string: String(repeating: "x", count: SettingValue.maximumStringBytes + 1))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try M03AppleheadersValue("")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try M03AppleheadersValue("safe\r\nInjected: value")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testCandidateValidationRejectsInvalidTypesScopesRevisionsAndEmptyValuesAtomically() throws {
        let fixture = try AppleheadersFixture()
        let current = try fixture.validatedSnapshot(revision: 7, entries: [])
        let invalidEntries: [[SettingCandidateEntry]] = [
            [try SettingCandidateEntry(identifier: "SET-115", value: .boolean(true))],
            [try SettingCandidateEntry(identifier: "grandSlam.service", value: .string(""))],
            [try SettingCandidateEntry(identifier: "unknown.appleheader", value: .string("x"))],
            [
                try SettingCandidateEntry(identifier: "SET-115", value: .string("one")),
                try SettingCandidateEntry(identifier: "grandSlam.service", value: .string("two"))
            ]
        ]
        for entries in invalidEntries {
            let result = try fixture.validate(initial: current, entries: entries)
            XCTAssertFalse(result.isValid)
            XCTAssertNil(result.proposedSnapshot)
            XCTAssertNil(result.proposedSnapshotID)
            XCTAssertTrue(result.normalizedChanges.isEmpty)
        }

        let globalScope = try fixture.scopeFor(account: false)
        let globalSnapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: globalScope.identity, schemaVersion: 1, revision: current.revision),
            scope: globalScope,
            settings: []
        )
        let globalSchema = try SettingSchema(registry: M03Settings.configurationRegistry())
        let globalCandidate = try fixture.candidate(
            scope: globalScope,
            against: globalSnapshot,
            entries: [try SettingCandidateEntry(identifier: "SET-115", value: .string("x"))]
        )
        let wrongScope = try globalSchema.validate(
            globalCandidate,
            against: globalSnapshot,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        XCTAssertFalse(wrongScope.isValid)
        XCTAssertNil(wrongScope.proposedSnapshot)

        let staleCandidate = try fixture.candidate(scope: fixture.scope, against: current, entries: [
            try SettingCandidateEntry(identifier: "SET-115", value: .string("x"))
        ])
        XCTAssertThrowsError(try fixture.schema.validate(
            staleCandidate,
            against: current,
            expectedRevision: current.revision.rawValue - 1,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let unsupported = try fixture.candidate(
            scope: fixture.scope,
            against: current,
            entries: [try SettingCandidateEntry(identifier: "SET-115", value: .string("x"))],
            schemaVersion: SettingSchema.v1Version + 1
        )
        let unsupportedResult = try fixture.schema.validate(
            unsupported,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(unsupportedResult.isValid)
        XCTAssertTrue(unsupportedResult.issues.contains { $0.code == .unsupportedSchemaVersion })
        XCTAssertEqual(current.revision.rawValue, 8, "Rejected candidates leave the last-good snapshot intact.")
    }

    func testProjectionUsesConfigurationPortAndBindsExactScopeAndRevision() async throws {
        let fixture = try AppleheadersFixture()
        let current = try fixture.validatedSnapshot(revision: 7, entries: [
            try SettingCandidateEntry(identifier: "SET-115", value: .string("per-account-service"))
        ])
        let port = M03ConfigurationPortStub(snapshot: current)
        let loaded = try await AppleheadersSettings.loadConfiguration(
            from: port,
            expectedScope: fixture.scope,
            expectedRevision: current.revision
        )
        XCTAssertEqual(loaded.scope, fixture.scope)
        XCTAssertEqual(loaded.revision, current.revision)
        XCTAssertEqual(loaded.grandSlamService.rawValue, "per-account-service")
        let firstReadCount = await port.snapshotCallCount
        XCTAssertEqual(firstReadCount, 1)

        do {
            _ = try await AppleheadersSettings.loadConfiguration(
                from: port,
                expectedScope: fixture.scope,
                expectedRevision: ConfigurationRevision(rawValue: current.revision.rawValue + 1)
            )
            XCTFail("An outdated expected revision must not publish a projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let globalScope = try fixture.scopeFor(account: false)
        do {
            _ = try await AppleheadersSettings.loadConfiguration(
                from: port,
                expectedScope: globalScope,
                expectedRevision: current.revision
            )
            XCTFail("Appleheaders configuration is account-scoped.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let finalReadCount = await port.snapshotCallCount
        XCTAssertEqual(finalReadCount, 2)
    }

    func testProjectionCancellationBeforeReadAndAfterReadDoesNotPublish() async throws {
        let fixture = try AppleheadersFixture()
        let snapshot = try fixture.validatedSnapshot(revision: 7, entries: [])

        let immediatePort = M03ConfigurationPortStub(snapshot: snapshot)
        let cancelledBeforeRead = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AppleheadersSettings.loadConfiguration(
                from: immediatePort,
                expectedScope: fixture.scope,
                expectedRevision: snapshot.revision
            )
        }
        do {
            _ = try await cancelledBeforeRead.value
            XCTFail("Cancellation before the read must stop projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let immediateReadCount = await immediatePort.snapshotCallCount
        XCTAssertEqual(immediateReadCount, 0)

        let gatedPort = M03GatedConfigurationPort(snapshot: snapshot)
        let cancelledAfterRead = Task {
            try await AppleheadersSettings.loadConfiguration(
                from: gatedPort,
                expectedScope: fixture.scope,
                expectedRevision: snapshot.revision
            )
        }
        await gatedPort.waitUntilReadStarts()
        cancelledAfterRead.cancel()
        await gatedPort.releaseSnapshot()
        do {
            _ = try await cancelledAfterRead.value
            XCTFail("Cancellation after the read must not publish a projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testRedactedValuesMigrationAndActualFailuresDoNotExposePrivateSentinels() async throws {
        let fixture = try AppleheadersFixture()
        let sentinel = "private-header-sentinel-115"
        let value = try M03AppleheadersValue(sentinel)
        let entry = try M03AppleheadersLegacyEntry(key: "private.legacy.key", value: SettingValue(string: sentinel))
        let migration = try AppleheadersSettings.migrateConfiguration(
            [entry],
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )
        let representations = [
            String(describing: value), String(reflecting: value),
            String(describing: entry), String(reflecting: entry),
            String(describing: migration), String(reflecting: migration),
            String(describing: try AppleheadersSettings.configurationDescriptors()[0]),
            String(reflecting: try AppleheadersSettings.configurationDescriptors()[0])
        ]
        for representation in representations {
            XCTAssertFalse(representation.contains(sentinel))
            XCTAssertFalse(representation.contains("private.legacy.key"))
        }

        let initial = try fixture.validatedSnapshot(revision: 7, entries: [])
        let projectedSentinels = (115...124).map { id -> (String, String) in
            let value = id == 119 ? String(repeating: "c0De", count: 16) : "private-header-sentinel-\(id)"
            return ("SET-\(id)", value)
        }
        let candidate = try fixture.validate(initial: initial, entries: projectedSentinels.map {
            try SettingCandidateEntry(identifier: $0.0, value: .string($0.1))
        })
        let projectedSnapshot = try XCTUnwrap(candidate.proposedSnapshot)
        let projection = try await AppleheadersSettings.loadConfiguration(
            from: M03ConfigurationPortStub(snapshot: projectedSnapshot),
            expectedScope: fixture.scope,
            expectedRevision: projectedSnapshot.revision
        )
        let projectionRepresentations = [String(describing: projection), String(reflecting: projection)]
        for representation in projectionRepresentations {
            for (_, privateValue) in projectedSentinels {
                XCTAssertFalse(representation.contains(privateValue))
            }
            XCTAssertFalse(representation.contains(fixture.accountSentinel))
        }

        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            [entry],
            sourceSchema: .version(1),
            sourceScopeProvenance: nil,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            XCTAssertFalse(String(describing: $0).contains(sentinel))
            XCTAssertFalse(String(reflecting: $0).contains("private.legacy.key"))
            XCTAssertFalse(String(describing: $0).contains(fixture.accountSentinel))
        }

        let invalidKey = try M03AppleheadersLegacyEntry(
            key: "appleAuth.appIDKey",
            value: SettingValue(string: sentinel)
        )
        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            [invalidKey],
            sourceSchema: .version(1),
            sourceScopeProvenance: fixture.scope,
            destinationScope: fixture.scope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            XCTAssertFalse(String(describing: $0).contains(sentinel))
            XCTAssertFalse(String(reflecting: $0).contains("appleAuth.appIDKey"))
            XCTAssertFalse(String(describing: $0).contains(fixture.accountSentinel))
        }
    }

    func testCompleteSchemaRejectsMalformedUnrelatedRowsAtM02Boundary() throws {
        let fixture = try AppleheadersFixture()
        let wrongValue = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-065"), scope: fixture.scope),
            value: try SettingValue(string: "not a boolean"),
            businessOwner: .accounts
        )
        let snapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: fixture.scope.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 7)),
            scope: fixture.scope,
            settings: [wrongValue]
        )
        let schema = try SettingSchema(registry: M03Settings.configurationRegistry())
        let issues = schema.validateSnapshot(snapshot)
        XCTAssertTrue(issues.contains {
            $0.settingID?.rawValue == "SET-065" && $0.code == .existingValueTypeMismatch
        })
    }

    private static func compatibilityPayload(totalBytes: Int) throws -> [M03AppleheadersLegacyEntry] {
        let count = 16
        let keys = (0..<count).map { String(format: "u%02d", $0) }
        let keyBytes = keys.reduce(0) { $0 + $1.utf8.count }
        var valueBytes = totalBytes - keyBytes
        var entries: [M03AppleheadersLegacyEntry] = []
        for (index, key) in keys.enumerated() {
            let remaining = count - index - 1
            let length = min(SettingValue.maximumStringBytes, valueBytes - remaining)
            entries.append(try M03AppleheadersLegacyEntry(
                key: key,
                value: SettingValue(string: String(repeating: "v", count: length))
            ))
            valueBytes -= length
        }
        XCTAssertEqual(valueBytes, 0)
        return entries
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}

private struct AppleheadersFixture {
    let scope: SettingScope
    let schema: SettingSchema
    let generations: ContextGenerations
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let accountSentinel = "account-sentinel-0020"

    init() throws {
        scope = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(2))
        )
        generations = ContextGenerations(account: AccountGeneration(rawValue: 11))
        schema = try SettingSchema(registry: M03Settings.configurationRegistry())
    }

    func scopeFor(installation suffix: UInt8) throws -> SettingScope {
        try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(suffix)),
            accountID: AccountID(rawValue: Self.uuid(2))
        )
    }

    func scopeFor(account: Bool) throws -> SettingScope {
        if account { return scope }
        return try SettingScope(installationID: InstallationID(rawValue: Self.uuid(1)))
    }

    func candidate(
        scope: SettingScope,
        against snapshot: ConfigSnapshot,
        entries: [SettingCandidateEntry],
        schemaVersion: UInt32 = SettingSchema.v1Version,
        contextRevision: UInt64? = nil
    ) throws -> ConfigurationCandidate {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: ConfigurationRevision(rawValue: contextRevision ?? snapshot.revision.rawValue),
            generations: scope.kind == .account ? generations : ContextGenerations(),
            deadline: OperationDeadline(instant: now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
        return try ConfigurationCandidate(
            schemaVersion: schemaVersion,
            scope: scope,
            baseSnapshotID: snapshot.id,
            context: context,
            entries: entries
        )
    }

    func validate(initial: ConfigSnapshot, entries: [SettingCandidateEntry]) throws -> SettingSchemaValidation {
        try schema.validate(
            candidate(scope: scope, against: initial, entries: entries),
            against: initial,
            expectedRevision: initial.revision.rawValue,
            currentGenerations: generations,
            at: now
        )
    }

    func validatedSnapshot(revision: UInt64, entries: [SettingCandidateEntry]) throws -> ConfigSnapshot {
        let initial = try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: scope,
            settings: []
        )
        let result = try validate(initial: initial, entries: entries)
        guard result.isValid, let snapshot = result.proposedSnapshot else {
            throw Failure(classification: FailureClassification(
                domain: .configuration,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ))
        }
        return snapshot
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}

private actor M03ConfigurationPortStub: ConfigurationPort {
    private let storedSnapshot: ConfigSnapshot
    private(set) var snapshotCallCount = 0

    init(snapshot: ConfigSnapshot) { storedSnapshot = snapshot }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        snapshotCallCount += 1
        return storedSnapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        throw Self.unavailable()
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        throw Self.unavailable()
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw Self.unavailable()
    }

    private static func unavailable() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .invalidInput,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}

private actor M03GatedConfigurationPort: ConfigurationPort {
    private let storedSnapshot: ConfigSnapshot
    private var readStartedContinuation: CheckedContinuation<Void, Never>?
    private var readStarted = false
    private var snapshotContinuation: CheckedContinuation<ConfigSnapshot, Never>?
    private var releaseRequested = false

    init(snapshot: ConfigSnapshot) { storedSnapshot = snapshot }

    func waitUntilReadStarts() async {
        if readStarted { return }
        await withCheckedContinuation { readStartedContinuation = $0 }
    }

    func releaseSnapshot() {
        releaseRequested = true
        guard let continuation = snapshotContinuation else { return }
        snapshotContinuation = nil
        continuation.resume(returning: storedSnapshot)
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        readStarted = true
        readStartedContinuation?.resume()
        readStartedContinuation = nil
        if releaseRequested { return storedSnapshot }
        return await withCheckedContinuation { snapshotContinuation = $0 }
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        throw M03ConfigurationPortStub.unavailableForTest()
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        throw M03ConfigurationPortStub.unavailableForTest()
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw M03ConfigurationPortStub.unavailableForTest()
    }
}

private extension M03ConfigurationPortStub {
    nonisolated static func unavailableForTest() -> Failure {
        Failure(classification: FailureClassification(
            domain: .configuration,
            code: .invalidInput,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}
