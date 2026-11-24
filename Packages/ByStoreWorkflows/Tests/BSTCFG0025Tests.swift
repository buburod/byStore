import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreWorkflows

final class BSTCFG0025Tests: XCTestCase {
    func testSET011RecognizedTypedAndLegacyValuesRemainInertAndUnchanged() throws {
        let scope = try Fixture.providerScope
        let typed = try Fixture.snapshot(
            scope: scope,
            settings: [try Fixture.typedSetting("SET-011", scope: scope, value: SettingValue(stringList: ["https://private.invalid"]))]
        )
        let legacy = try Fixture.snapshot(
            scope: scope,
            compatibilityEntries: [Fixture.compatibility("menuAnisetteServersList", value: SettingValue(stringList: ["https://private.invalid"]))]
        )

        let typedResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: typed, expectedScope: scope, expectedRevision: typed.revision
        )
        let legacyResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: legacy, expectedScope: scope, expectedRevision: legacy.revision
        )

        XCTAssertEqual(typedResult.sourceSnapshot, typed)
        XCTAssertEqual(typedResult.settings.map(\.id.rawValue), ["SET-011"])
        XCTAssertEqual(typedResult.settings.first?.representation, .typedSetting)
        XCTAssertEqual(legacyResult.sourceSnapshot, legacy)
        XCTAssertEqual(legacyResult.settings.map(\.id.rawValue), ["SET-011"])
        XCTAssertEqual(legacyResult.settings.first?.representation, .retainedLegacyEntry)
        XCTAssertTrue(legacyResult.settings.allSatisfy { !$0.isActive })
        XCTAssertTrue(legacyResult.settings.first?.explanation.contains("no active behavior") == true)
    }

    func testSET037RecognizedTypedAndLegacyValuesRemainInertAndUnchanged() throws {
        let scope = try Fixture.teamScope
        let typed = try Fixture.snapshot(
            scope: scope,
            settings: [try Fixture.typedSetting("SET-037", scope: scope, value: SettingValue(boolean: true), owner: .developerPortal)]
        )
        let legacy = try Fixture.snapshot(
            scope: scope,
            compatibilityEntries: [Fixture.compatibility("freeAcctAppIdDeletion", value: SettingValue(boolean: true))]
        )

        let typedResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: typed, expectedScope: scope, expectedRevision: typed.revision
        )
        let legacyResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: legacy, expectedScope: scope, expectedRevision: legacy.revision
        )

        XCTAssertEqual(typedResult.sourceSnapshot, typed)
        XCTAssertEqual(typedResult.settings.first?.representation, .typedSetting)
        XCTAssertEqual(legacyResult.sourceSnapshot, legacy)
        XCTAssertEqual(legacyResult.settings.map(\.id.rawValue), ["SET-037"])
        XCTAssertEqual(legacyResult.settings.first?.representation, .retainedLegacyEntry)
        XCTAssertFalse(legacyResult.settings[0].isActive)
    }

    func testBothSettingsCoexistInTheirCanonicalIndependentScopes() throws {
        let providerScope = try Fixture.providerScope
        let teamScope = try Fixture.teamScope
        let providerSnapshot = try Fixture.snapshot(
            scope: providerScope,
            compatibilityEntries: [Fixture.compatibility("menuAnisetteServersList", value: SettingValue(stringList: ["one", "two"]))]
        )
        let teamSnapshot = try Fixture.snapshot(
            scope: teamScope,
            compatibilityEntries: [Fixture.compatibility("freeAcctAppIdDeletion", value: SettingValue(boolean: false))]
        )

        let providerResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: providerSnapshot, expectedScope: providerScope, expectedRevision: providerSnapshot.revision
        )
        let teamResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: teamSnapshot, expectedScope: teamScope, expectedRevision: teamSnapshot.revision
        )

        XCTAssertEqual(providerResult.settings.map(\.id.rawValue), ["SET-011"])
        XCTAssertEqual(teamResult.settings.map(\.id.rawValue), ["SET-037"])
        XCTAssertEqual(providerResult.sourceSnapshot.compatibilityEntries, providerSnapshot.compatibilityEntries)
        XCTAssertEqual(teamResult.sourceSnapshot.compatibilityEntries, teamSnapshot.compatibilityEntries)
    }

    func testUnrelatedTypedConfigurationAndUnknownLegacyValuesArePreserved() throws {
        let scope = try Fixture.providerScope
        let active = try Fixture.typedSetting(
            "SET-009", scope: scope, value: try SettingValue(string: "https://ani.sidestore.io"), owner: .anisette
        )
        let unknown = try Fixture.compatibility(
            "private-unknown-key-sentinel", value: try SettingValue(string: "private-value-sentinel")
        )
        let inert = try Fixture.compatibility("menuAnisetteServersList", value: SettingValue(stringList: ["private-server-sentinel"]))
        let snapshot = try Fixture.snapshot(scope: scope, settings: [active], compatibilityEntries: [unknown, inert])

        let result = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: snapshot, expectedScope: scope, expectedRevision: snapshot.revision
        )

        XCTAssertEqual(result.sourceSnapshot, snapshot)
        XCTAssertEqual(result.sourceSnapshot.setting(try SettingID("SET-009")), active)
        XCTAssertEqual(result.unrelatedCompatibilityEntryCount, 1)
        XCTAssertEqual(result.settings.map(\.id.rawValue), ["SET-011"])
        XCTAssertEqual(result.sourceSnapshot.compatibilityEntries, [unknown, inert])
        let publicRepresentations = [
            String(describing: result), String(reflecting: result),
            String(describing: result.sourceSnapshot), String(reflecting: result.sourceSnapshot),
            String(describing: result.settings[0]), String(reflecting: result.settings[0])
        ]
        for representation in publicRepresentations {
            XCTAssertFalse(representation.contains("private-value-sentinel"))
            XCTAssertFalse(representation.contains("private-unknown-key-sentinel"))
            XCTAssertFalse(representation.contains("private-server-sentinel"))
            XCTAssertFalse(representation.contains("https://ani.sidestore.io"))
        }
    }

    func testRepeatedInspectionIsIdempotentAndMetadataOrderingIsDeterministic() throws {
        let scope = try Fixture.teamScope
        let entries = [
            try Fixture.compatibility("freeAcctAppIdDeletion", value: SettingValue(boolean: false)),
            try Fixture.compatibility("SET-037", value: SettingValue(boolean: false))
        ]
        let snapshot = try Fixture.snapshot(scope: scope, compatibilityEntries: entries)

        let failure = try Fixture.inspectFailure(snapshot: snapshot, scope: scope)
        XCTAssertEqual(failure.code, .invalidInput, "Two accepted spellings for one setting are ambiguous.")

        let single = try Fixture.snapshot(scope: scope, compatibilityEntries: [entries[0]])
        let first = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: single, expectedScope: scope, expectedRevision: single.revision
        )
        let second = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: single, expectedScope: scope, expectedRevision: single.revision
        )
        XCTAssertEqual(first, second)
        let _: any Sendable = first
        let _: any Sendable = first.settings
    }

    func testOriginalReversedAndDeterministicallyShuffledInputsClassifyEquivalently() throws {
        let scope = try Fixture.providerScope
        let firstEntry = try Fixture.compatibility("menuAnisetteServersList", value: SettingValue(stringList: ["private-list-value"]))
        let unknownEntryA = try Fixture.compatibility("unrelated-private-key-a", value: try SettingValue(string: "unrelated-private-value-a"))
        let unknownEntryB = try Fixture.compatibility("unrelated-private-key-b", value: try SettingValue(string: "unrelated-private-value-b"))
        let permutations = [
            [firstEntry, unknownEntryA, unknownEntryB],
            [unknownEntryB, unknownEntryA, firstEntry],
            [unknownEntryA, firstEntry, unknownEntryB]
        ]
        let results = try permutations.map { entries in
            let snapshot = try Fixture.snapshot(scope: scope, compatibilityEntries: entries)
            return (
                entries: entries,
                snapshot: snapshot,
                result: try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
                    snapshot: snapshot, expectedScope: scope, expectedRevision: snapshot.revision
                )
            )
        }

        for item in results {
            XCTAssertEqual(item.result.sourceSnapshot, item.snapshot)
            XCTAssertEqual(item.result.sourceSnapshot.compatibilityEntries, item.entries)
            XCTAssertEqual(item.result.settings, results[0].result.settings)
            XCTAssertEqual(item.result.unrelatedCompatibilityEntryCount, 2)
        }
    }

    func testWrongScopeLegacyEntryRemainsOpaqueAndDoesNotAffectOwnerProjection() throws {
        let scope = try Fixture.providerScope
        let legacy = try Fixture.compatibility("freeAcctAppIdDeletion", value: SettingValue(boolean: true))
        let snapshot = try Fixture.snapshot(scope: scope, compatibilityEntries: [legacy])

        let result = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: snapshot, expectedScope: scope, expectedRevision: snapshot.revision
        )

        XCTAssertEqual(result.settings.first?.representation, .retainedOutOfScopeEntry)
        XCTAssertEqual(result.sourceSnapshot.compatibilityEntries, [legacy])

        let teamSnapshot = try Fixture.snapshot(
            scope: Fixture.teamScope,
            compatibilityEntries: [legacy]
        )
        let projection = try M05TeamConfiguration(
            snapshot: teamSnapshot, expectedScope: Fixture.teamScope, expectedRevision: teamSnapshot.revision
        )
        XCTAssertFalse(projection.freeAccountAppIDDeletionCompatibilityValue,
                       "A legacy compatibility row is not an active typed owner value.")
    }

    func testMalformedRecognizedValuesAreRejectedWithoutReturningAChangedSnapshot() throws {
        let providerScope = try Fixture.providerScope
        let badList = try Fixture.snapshot(
            scope: providerScope,
            compatibilityEntries: [Fixture.compatibility("menuAnisetteServersList", value: SettingValue(boolean: true))]
        )
        XCTAssertEqual(try Fixture.inspectFailure(snapshot: badList, scope: providerScope).code, .invalidInput)

        let privateValue = "private-server-value-sentinel"
        let privateValueSnapshot = try Fixture.snapshot(
            scope: providerScope,
            compatibilityEntries: [Fixture.compatibility("menuAnisetteServersList", value: try SettingValue(string: privateValue))]
        )
        let privateValueFailure = try Fixture.inspectFailure(snapshot: privateValueSnapshot, scope: providerScope)
        XCTAssertEqual(privateValueFailure.code, .invalidInput)
        XCTAssertFalse(String(describing: privateValueFailure).contains(privateValue))
        XCTAssertFalse(String(reflecting: privateValueFailure).contains(privateValue))

        let teamScope = try Fixture.teamScope
        let badBoolean = try Fixture.snapshot(
            scope: teamScope,
            compatibilityEntries: [Fixture.compatibility("freeAcctAppIdDeletion", value: try SettingValue(string: "true"))]
        )
        XCTAssertEqual(try Fixture.inspectFailure(snapshot: badBoolean, scope: teamScope).code, .invalidInput)
    }

    func testConflictingLegacyAliasesAreRejectedAndTypedPlusLegacyCoexist() throws {
        let scope = try Fixture.teamScope
        let alias = try Fixture.compatibility("freeAcctAppIdDeletion", value: SettingValue(boolean: true))
        let canonical = try Fixture.compatibility("SET-037", value: SettingValue(boolean: false))
        let aliasAndCanonical = try Fixture.snapshot(scope: scope, compatibilityEntries: [alias, canonical])
        XCTAssertEqual(try Fixture.inspectFailure(snapshot: aliasAndCanonical, scope: scope).code, .invalidInput)

        let typed = try Fixture.typedSetting("SET-037", scope: scope, value: SettingValue(boolean: true), owner: .developerPortal)
        let typedAndAlias = try Fixture.snapshot(scope: scope, settings: [typed], compatibilityEntries: [alias])
        let result = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: typedAndAlias, expectedScope: scope, expectedRevision: typedAndAlias.revision
        )
        XCTAssertEqual(Set(result.settings.map(\.representation)), [.typedSetting, .retainedLegacyEntry])
        XCTAssertEqual(result.sourceSnapshot, typedAndAlias,
                       "The typed row and inert legacy payload remain separate, unchanged representations.")
    }

    func testContradictoryTypedAndLegacyValuesRemainIndependentAndInert() throws {
        let providerScope = try Fixture.providerScope
        let providerTypedValue = try SettingValue(stringList: ["typed-server"])
        let providerLegacyValue = try SettingValue(stringList: ["legacy-server"])
        let providerTyped = try Fixture.typedSetting("SET-011", scope: providerScope, value: providerTypedValue)
        let providerLegacy = try Fixture.compatibility("menuAnisetteServersList", value: providerLegacyValue)
        let providerUnknown = try Fixture.compatibility("opaque-private-key", value: try SettingValue(string: "opaque-private-value"))
        let providerSnapshot = try Fixture.snapshot(
            scope: providerScope, settings: [providerTyped], compatibilityEntries: [providerLegacy, providerUnknown]
        )
        let providerResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: providerSnapshot, expectedScope: providerScope, expectedRevision: providerSnapshot.revision
        )
        XCTAssertEqual(providerResult.sourceSnapshot.setting(try SettingID("SET-011"))?.value, providerTypedValue)
        XCTAssertEqual(providerResult.sourceSnapshot.compatibilityEntries, [providerLegacy, providerUnknown])
        XCTAssertEqual(Set(providerResult.settings.map(\.representation)), [.typedSetting, .retainedLegacyEntry])
        XCTAssertTrue(providerResult.settings.allSatisfy { !$0.isActive })

        let teamScope = try Fixture.teamScope
        for (typedValue, legacyValue) in [(true, false), (false, true)] {
            let typedSetting = try Fixture.typedSetting(
                "SET-037", scope: teamScope, value: SettingValue(boolean: typedValue), owner: .developerPortal
            )
            let legacyEntry = try Fixture.compatibility(
                "freeAcctAppIdDeletion", value: SettingValue(boolean: legacyValue)
            )
            let unknownEntry = try Fixture.compatibility(
                "opaque-team-private-key", value: try SettingValue(string: "opaque-team-private-value")
            )
            let snapshot = try Fixture.snapshot(
                scope: teamScope, settings: [typedSetting], compatibilityEntries: [legacyEntry, unknownEntry]
            )
            let result = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
                snapshot: snapshot, expectedScope: teamScope, expectedRevision: snapshot.revision
            )
            XCTAssertEqual(result.sourceSnapshot.setting(try SettingID("SET-037"))?.value, SettingValue(boolean: typedValue))
            XCTAssertEqual(result.sourceSnapshot.compatibilityEntries, [legacyEntry, unknownEntry])
            XCTAssertEqual(Set(result.settings.map(\.representation)), [.typedSetting, .retainedLegacyEntry])
            XCTAssertTrue(result.settings.allSatisfy { !$0.isActive })
        }
    }

    func testTypedCompatibilityValuesRequireCanonicalOwnerAndScope() throws {
        let providerScope = try Fixture.providerScope
        let teamScope = try Fixture.teamScope

        let validProvider = try Fixture.snapshot(
            scope: providerScope,
            settings: [try Fixture.typedSetting("SET-011", scope: providerScope, value: SettingValue(stringList: ["valid"]))]
        )
        let validTeam = try Fixture.snapshot(
            scope: teamScope,
            settings: [try Fixture.typedSetting("SET-037", scope: teamScope, value: SettingValue(boolean: true), owner: .developerPortal)]
        )
        XCTAssertEqual(try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: validProvider, expectedScope: providerScope, expectedRevision: validProvider.revision
        ).settings.first?.representation, .typedSetting)
        XCTAssertEqual(try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: validTeam, expectedScope: teamScope, expectedRevision: validTeam.revision
        ).settings.first?.representation, .typedSetting)

        let set011WrongScope = try Fixture.snapshot(
            scope: teamScope,
            settings: [try Fixture.typedSetting("SET-011", scope: teamScope, value: SettingValue(stringList: ["wrong-scope"]))]
        )
        let set037WrongScope = try Fixture.snapshot(
            scope: providerScope,
            settings: [try Fixture.typedSetting("SET-037", scope: providerScope, value: SettingValue(boolean: true), owner: .developerPortal)]
        )
        let set011WrongOwner = try Fixture.snapshot(
            scope: providerScope,
            settings: [try Fixture.typedSetting("SET-011", scope: providerScope, value: SettingValue(stringList: ["wrong-owner"]), owner: .configuration)]
        )
        let set037WrongOwner = try Fixture.snapshot(
            scope: teamScope,
            settings: [try Fixture.typedSetting("SET-037", scope: teamScope, value: SettingValue(boolean: true), owner: .configuration)]
        )

        for snapshot in [set011WrongScope, set037WrongScope, set011WrongOwner, set037WrongOwner] {
            XCTAssertEqual(try Fixture.inspectFailure(snapshot: snapshot, scope: snapshot.scope).code, .invalidInput)
        }
        XCTAssertEqual(set011WrongScope.setting(try SettingID("SET-011"))?.value, try SettingValue(stringList: ["wrong-scope"]))

        let providerScopedSetting = try Fixture.typedSetting(
            "SET-011", scope: providerScope, value: SettingValue(stringList: ["valid-metadata"])
        )
        XCTAssertThrowsError(try Fixture.snapshot(scope: teamScope, settings: [providerScopedSetting])) { error in
            guard let failure = error as? Failure else {
                return XCTFail("Expected the structural snapshot validator to reject a row with a foreign scope identity.")
            }
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertFalse(String(describing: failure).contains("fixture-provider"))
            XCTAssertFalse(String(reflecting: failure).contains("fixture-provider"))
        }
    }

    func testStaleScopeRevisionAndUnsupportedSchemaFailWithTypedRedactedFailures() throws {
        let scope = try Fixture.providerScope
        let snapshot = try Fixture.snapshot(scope: scope)
        let privateTeamID = "PRIV000064"
        let otherScope = try SettingScope(
            installationID: Fixture.installation,
            accountID: Fixture.account,
            teamID: AppleTeamID(rawValue: privateTeamID)
        )

        let scopeFailure = try Fixture.inspectFailure(snapshot: snapshot, scope: otherScope)
        let revisionFailure = try UnconsumedCompatibilitySettings.inspectFailure(
            snapshot: snapshot, expectedScope: scope,
            expectedRevision: ConfigurationRevision(rawValue: snapshot.revision.rawValue + 1)
        )
        let unsupported = try Fixture.snapshot(scope: scope, schemaVersion: 2)
        let schemaFailure = try Fixture.inspectFailure(snapshot: unsupported, scope: scope)

        XCTAssertEqual(scopeFailure.code, .staleGeneration)
        XCTAssertEqual(revisionFailure.code, .staleGeneration)
        XCTAssertEqual(schemaFailure.code, .invalidInput)
        for failure in [scopeFailure, revisionFailure, schemaFailure] {
            XCTAssertFalse(String(describing: failure).contains("private"))
            XCTAssertFalse(String(reflecting: failure).contains("private"))
        }
        XCTAssertFalse(String(describing: scopeFailure).contains(privateTeamID))
        XCTAssertFalse(String(reflecting: scopeFailure).contains(privateTeamID))
    }

    func testUnrelatedProviderConfigurationChangeRetainsInertAndUnknownEntries() throws {
        let scope = try Fixture.providerScope
        let legacy = try Fixture.compatibility("menuAnisetteServersList", value: SettingValue(stringList: ["private-anisette-value"]))
        let unknown = try Fixture.compatibility("private-unknown-key", value: try SettingValue(string: "private-unknown-value"))
        let snapshot = try Fixture.snapshot(scope: scope, compatibilityEntries: [legacy, unknown])
        let context = try FrozenContext(
            operationID: OperationID(Fixture.uuid(25)),
            scope: scope.identity,
            configurationRevision: snapshot.revision,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground
        )
        let candidate = try ConfigurationCandidate(
            scope: scope,
            baseSnapshotID: snapshot.id,
            context: context,
            entries: [try SettingCandidateEntry(identifier: "SET-009", value: .string("https://ani.sidestore.io"))]
        )
        let schema = try SettingSchema(descriptors: ProviderSettings.configurationDescriptors())

        let validation = try schema.validate(
            candidate,
            against: snapshot,
            expectedRevision: snapshot.revision.rawValue,
            currentGenerations: context.generations,
            at: Date(timeIntervalSince1970: 1_900_000_000)
        )

        XCTAssertTrue(validation.isValid)
        let proposed = try XCTUnwrap(validation.proposedSnapshot)
        XCTAssertEqual(proposed.revision.rawValue, snapshot.revision.rawValue + 1)
        XCTAssertEqual(proposed.compatibilityEntries, snapshot.compatibilityEntries)
        XCTAssertEqual(proposed.compatibilityEntries, [legacy, unknown])
        XCTAssertTrue(validation.description.contains("redacted"))
        let inertResult = try UnconsumedCompatibilitySettings.classifyValidatedSnapshot(
            snapshot: proposed, expectedScope: scope, expectedRevision: proposed.revision
        )
        XCTAssertEqual(inertResult.settings.map(\.id.rawValue), ["SET-011", "SET-011"])
        XCTAssertEqual(Set(inertResult.settings.map(\.representation)), [.typedSetting, .retainedLegacyEntry])
        XCTAssertEqual(inertResult.unrelatedCompatibilityEntryCount, 1)
    }
}

private enum Fixture {
    static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }

    static let installation = InstallationID(uuid(1))
    static let account = AccountID(uuid(2))
    static let revision = ConfigurationRevision(rawValue: 7)

    static var providerScope: SettingScope {
        get throws {
            try SettingScope(
                installationID: installation,
                accountID: account,
                providerID: ProviderID(rawValue: "fixture-provider")
            )
        }
    }

    static var teamScope: SettingScope {
        get throws {
            try SettingScope(
                installationID: installation,
                accountID: account,
                teamID: AppleTeamID(rawValue: "TEAM000025")
            )
        }
    }

    static func snapshot(
        scope: SettingScope,
        schemaVersion: UInt32 = SettingSchema.v1Version,
        revision: ConfigurationRevision = Fixture.revision,
        settings: [ConfigurationSetting] = [],
        compatibilityEntries: [ConfigurationCompatibilityEntry] = []
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: schemaVersion, revision: revision),
            scope: scope,
            settings: settings,
            compatibilityEntries: compatibilityEntries
        )
    }

    static func typedSetting(
        _ rawID: String,
        scope: SettingScope,
        value: SettingValue,
        owner: ConfigurationModule = .anisette
    ) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(rawID), scope: scope),
            value: value,
            businessOwner: owner
        )
    }

    static func compatibility(_ key: String, value: SettingValue) throws -> ConfigurationCompatibilityEntry {
        try ConfigurationCompatibilityEntry(legacyKey: key, value: value)
    }

    static func inspectFailure(snapshot: ConfigSnapshot, scope: SettingScope) throws -> Failure {
        try UnconsumedCompatibilitySettings.inspectFailure(
            snapshot: snapshot, expectedScope: scope, expectedRevision: snapshot.revision
        )
    }
}

private extension UnconsumedCompatibilitySettings {
    static func inspectFailure(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws -> Failure {
        do {
            _ = try classifyValidatedSnapshot(snapshot: snapshot, expectedScope: expectedScope, expectedRevision: expectedRevision)
            XCTFail("Expected invalid or stale input to fail.")
            return Failure(classification: FailureClassification(
                domain: .configuration, code: .invariantViolation, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none
            ))
        } catch let failure as Failure {
            return failure
        }
    }
}
