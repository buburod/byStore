import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0001Tests: XCTestCase {
    func testRegistryIsImmutableAndSeparatesUpstreamFromAcceptedOverride() throws {
        let fixture = try SchemaFixture()
        let empty = try SettingDescriptorRegistry()
        let populated = try empty.adding(fixture.descriptor)

        XCTAssertTrue(empty.descriptors.isEmpty)
        XCTAssertEqual(populated.descriptors.count, 1)
        XCTAssertEqual(fixture.descriptor.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(fixture.descriptor.acceptedOverride, .value(SettingValue(boolean: false)))
        XCTAssertEqual(fixture.descriptor.defaultOrigin, .acceptedByStoreOverride)
        XCTAssertEqual(fixture.descriptor.effectiveDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(populated.resolve("legacy-debug")?.id, fixture.settingID)
        XCTAssertTrue(populated.resolve("legacy-debug")?.usedAlias == true)
    }

    func testMissingValueResolvesAcceptedDefaultWithoutMutatingCurrentSnapshot() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let empty = try ConfigSnapshot(id: fixture.snapshotID, scope: fixture.scope, settings: [])
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: fixture.context(),
            entries: []
        )

        let result = try schema.validate(
            candidate,
            against: empty,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.proposedSnapshot?.setting(fixture.settingID)?.value.booleanValue, false)
        XCTAssertEqual(result.proposedSnapshotID?.revision.rawValue, 8)
        XCTAssertEqual(result.diff.entries.first?.newOrigin, .acceptedByStoreOverride)
        XCTAssertTrue(empty.settings.isEmpty)
    }

    func testValidTypedCandidateNormalizesAliasAndPreservesRevisionBinding() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: [SettingCandidateEntry(identifier: "legacy-debug", value: .boolean(true))]
        )

        let result = try schema.validate(
            candidate,
            against: fixture.current,
            expectedRevision: 7,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.normalizedChanges.count, 1)
        XCTAssertEqual(result.normalizedChanges[0].identity.id, fixture.settingID)
        XCTAssertEqual(result.proposedSnapshot?.setting(fixture.settingID)?.value.booleanValue, true)
        XCTAssertEqual(result.proposedSnapshot?.id.scope, fixture.scope.identity)
        XCTAssertEqual(result.proposedSnapshot?.schemaVersion, 1)
    }

    func testWrongTypeUnsupportedValueAndUnknownIdentifierAreAllRejected() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: [
                SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .string("wrong")),
                SettingCandidateEntry(identifier: "SET-051", value: .boolean(true))
            ]
        )
        let result = try schema.validate(
            candidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(result.isValid)
        XCTAssertNil(result.proposedSnapshot)
        XCTAssertEqual(Set(result.issues.map(\.code)), [.wrongValueType, .unknownIdentifier])
        XCTAssertEqual(fixture.current.setting(fixture.settingID)?.value.booleanValue, false)

        let restricted = try SettingDescriptor(
            id: fixture.settingID,
            valueKind: .boolean,
            upstreamDefault: .value(SettingValue(boolean: false)),
            allowedValues: [SettingValue(boolean: false)],
            aliases: ["legacy-debug"],
            businessOwner: .accounts,
            scopes: [.account],
            migration: .versionedRevalidation,
            effect: .nextOperation,
            transition: .none
        )
        let restrictedResult = try SettingSchema(descriptors: [restricted]).validate(
            try ConfigurationCandidate(
                scope: fixture.scope,
                baseSnapshotID: fixture.current.id,
                context: fixture.context(),
                entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true))]
            ),
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertEqual(restrictedResult.issues.map(\.code), [.valueNotAllowed])
    }

    func testDuplicateCanonicalAndAliasEntriesAreRejectedWithoutChoosingAWinner() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: [
                SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true)),
                SettingCandidateEntry(identifier: "legacy-debug", value: .boolean(false))
            ]
        )
        let result = try schema.validate(
            candidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.issues.map(\.code), [.aliasConflict])
        XCTAssertNil(result.proposedSnapshot)

        XCTAssertThrowsError(try SettingDescriptorRegistry(descriptors: [fixture.descriptor, fixture.descriptor])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testStaleRevisionAndGenerationAreRejectedBeforeNormalization() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let staleID = ConfigSnapshotID(
            scope: fixture.scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 6)
        )
        let stale = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: staleID,
            context: fixture.context(configurationRevision: ConfigurationRevision(rawValue: 6)),
            entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true))]
        )
        XCTAssertThrowsError(try schema.validate(
            stale,
            against: fixture.current,
            expectedRevision: 6,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let newerGenerations = ContextGenerations(account: AccountGeneration(rawValue: 5))
        let currentCandidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true))]
        )
        XCTAssertThrowsError(try schema.validate(
            currentCandidate,
            against: fixture.current,
            expectedRevision: 7,
            currentGenerations: newerGenerations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testCompleteCandidateValidationNeverPartiallyAcceptsAValidEntry() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: [
                SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true)),
                SettingCandidateEntry(identifier: "unknown-legacy-key", value: .boolean(true))
            ]
        )
        let result = try schema.validate(
            candidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(result.isValid)
        XCTAssertNil(result.proposedSnapshot)
        XCTAssertTrue(result.normalizedChanges.isEmpty)
        XCTAssertEqual(fixture.current.revision.rawValue, 7)
        XCTAssertEqual(fixture.current.setting(fixture.settingID)?.value.booleanValue, false)
    }

    func testExistingSnapshotIsValidatedAgainstTheCompleteRegistry() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let unknownID = try SettingID("SET-051")
        let current = try ConfigSnapshot(
            id: fixture.snapshotID,
            scope: fixture.scope,
            settings: [
                ConfigurationSetting(
                    identity: SettingIdentity(id: fixture.settingID, scope: fixture.scope),
                    value: try SettingValue(string: "wrong-type"),
                    businessOwner: .accounts
                ),
                ConfigurationSetting(
                    identity: SettingIdentity(id: unknownID, scope: fixture.scope),
                    value: SettingValue(boolean: true),
                    businessOwner: .accounts
                )
            ]
        )
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: current.id,
            context: fixture.context(),
            entries: []
        )

        let result = try schema.validate(
            candidate,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertFalse(result.isValid)
        XCTAssertNil(result.proposedSnapshot)
        XCTAssertEqual(
            Set(result.issues.map(\.code)),
            [.existingUnknownIdentifier, .existingValueTypeMismatch]
        )
    }

    func testMissingContextFailsClosedAndMatchingGenerationsSucceed() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let detached = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            entries: []
        )
        XCTAssertThrowsError(try schema.validate(
            detached,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: []
        )
        let accepted = try schema.validate(
            candidate: candidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(accepted.isValid)
    }

    func testExplicitValueEqualToExistingValueProducesNoValueDiff() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context,
            entries: [
                SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(false))
            ]
        )

        let result = try schema.validate(
            candidate: candidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        XCTAssertTrue(result.diff.entries.isEmpty)
        XCTAssertEqual(result.normalizedChanges.count, 1)
        XCTAssertEqual(result.proposedSnapshot?.revision.rawValue, fixture.current.revision.rawValue + 1)
    }

    func testAcceptedNoOpCandidateAdvancesRevisionAfterAtomicValidation() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: []
        )

        let result = try schema.validate(
            candidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.proposedSnapshotID?.revision.rawValue, 8)
        XCTAssertTrue(result.normalizedChanges.isEmpty)
        XCTAssertTrue(result.diff.isEmpty)
    }

    func testRedactedDiffNeverContainsSensitiveValues() throws {
        let fixture = try SchemaFixture(secret: true)
        let schema = try fixture.schema()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .string("new-secret"))]
        )
        let result = try schema.validate(
            candidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(result.isValid)
        XCTAssertFalse(String(describing: result.diff).contains("new-secret"))
        XCTAssertFalse(String(reflecting: result.diff).contains("synthetic-secret"))
        XCTAssertFalse(String(describing: result).contains("new-secret"))
    }

    func testUpstreamDefaultRemainsDistinctWhenNoOverrideIsAccepted() throws {
        let fixture = try SchemaFixture()
        let descriptor = try SettingDescriptor(
            id: fixture.settingID,
            valueKind: .boolean,
            upstreamDefault: .value(SettingValue(boolean: true)),
            businessOwner: .accounts,
            scopes: [.account],
            migration: .versionedRevalidation,
            effect: .nextOperation,
            transition: .none
        )
        let schema = try SettingSchema(descriptors: [descriptor])
        let empty = try ConfigSnapshot(id: fixture.snapshotID, scope: fixture.scope, settings: [])
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: fixture.context(),
            entries: []
        )
        let result = try schema.validate(
            candidate,
            against: empty,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.proposedSnapshot?.setting(fixture.settingID)?.value.booleanValue, true)
        XCTAssertEqual(result.diff.entries.first?.newOrigin, .upstreamDefault)
    }

    func testExplicitValueEqualToEffectiveDefaultRetainsExplicitProvenance() throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let empty = try ConfigSnapshot(id: fixture.snapshotID, scope: fixture.scope, settings: [])
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: fixture.context(),
            entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(false))]
        )

        let result = try schema.validate(
            candidate,
            against: empty,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.diff.entries.first?.newOrigin, .explicitCandidate)
    }

    func testTaggedCandidateCodableRoundTripPreservesTypedValues() throws {
        let fixture = try SchemaFixture()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(),
            entries: [
                SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true)),
                SettingCandidateEntry(identifier: "SET-051", value: .date(fixture.now)),
                try SettingCandidateEntry.reset("legacy-debug")
            ]
        )
        let data = try JSONEncoder().encode(candidate)
        let decoded = try JSONDecoder().decode(ConfigurationCandidate.self, from: data)
        XCTAssertEqual(decoded, candidate)
        XCTAssertTrue(String(data: data, encoding: .utf8)?.contains("synthetic-secret") == false)
    }

    func testCandidateDecodingReappliesIdentifierBounds() throws {
        let fixture = try SchemaFixture()
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true))]
        )
        var encoded = try XCTUnwrap(String(data: JSONEncoder().encode(candidate), encoding: .utf8))
        encoded = encoded.replacingOccurrences(of: fixture.settingID.rawValue, with: "bad identifier")

        XCTAssertThrowsError(try JSONDecoder().decode(ConfigurationCandidate.self, from: Data(encoded.utf8)))
    }

    func testCandidateValueDecodingRejectsOversizedCollectionsBeforeAcceptance() throws {
        let oversizedList: [String: Any] = [
            "type": SettingValueKind.stringList.rawValue,
            "value": Array(repeating: "x", count: SettingValue.maximumListCount + 1)
        ]
        let listData = try JSONSerialization.data(withJSONObject: oversizedList)
        XCTAssertThrowsError(try JSONDecoder().decode(SettingCandidateValue.self, from: listData))

        var mapValues: [String: String] = [:]
        for index in 0...(SettingStringMap.maximumEntries) {
            mapValues["k\(index)"] = "v"
        }
        let oversizedMap: [String: Any] = [
            "type": SettingValueKind.stringMap.rawValue,
            "value": mapValues
        ]
        let mapData = try JSONSerialization.data(withJSONObject: oversizedMap)
        XCTAssertThrowsError(try JSONDecoder().decode(SettingCandidateValue.self, from: mapData))
    }

    func testExpiredContextAndCancellationAreTypedAndSideEffectFree() async throws {
        let fixture = try SchemaFixture()
        let schema = try fixture.schema()
        let expired = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            context: fixture.context(deadline: fixture.now.addingTimeInterval(-1)),
            entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true))]
        )
        XCTAssertThrowsError(try schema.validate(
            expired,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertEqual(fixture.current.setting(fixture.settingID)?.value.booleanValue, false)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try schema.validate(
                try ConfigurationCandidate(
                    scope: fixture.scope,
                    baseSnapshotID: fixture.current.id,
                    context: fixture.context(),
                    entries: [SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .boolean(true))]
                ),
                against: fixture.current,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
    }

    func testPublicSchemaValuesAreSendableAndDescriptionsAreRedacted() throws {
        requireSendable(SettingSchema.self)
        requireSendable(SettingDescriptor.self)
        requireSendable(SettingDescriptorRegistry.self)
        requireSendable(ConfigurationCandidate.self)
        requireSendable(SettingSchemaValidation.self)
        requireSendable(SettingRedactedDiff.self)
        let fixture = try SchemaFixture(secret: true)
        XCTAssertFalse(String(describing: fixture.descriptor).contains("synthetic-secret"))
        XCTAssertFalse(String(reflecting: fixture.descriptor).contains("synthetic-secret"))
    }
}

private struct SchemaFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let settingID: SettingID
    let scope: SettingScope
    let generations: ContextGenerations
    let context: FrozenContext
    let snapshotID: ConfigSnapshotID
    let current: ConfigSnapshot
    let descriptor: SettingDescriptor

    init(secret: Bool = false) throws {
        settingID = try SettingID("SET-050")
        scope = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(2))
        )
        generations = ContextGenerations(account: AccountGeneration(rawValue: 4))
        context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: ConfigurationRevision(rawValue: 7),
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
        snapshotID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 7)
        )
        let sourceDefault: ConfigurationDefault
        let override: ConfigurationDefault
        let kind: SettingValueKind
        let allowed: [SettingValue]
        if secret {
            sourceDefault = .value(try SettingValue(string: "synthetic-secret"))
            override = .absent
            kind = .string
            allowed = []
        } else {
            sourceDefault = .value(SettingValue(boolean: true))
            override = .value(SettingValue(boolean: false))
            kind = .boolean
            allowed = [SettingValue(boolean: false), SettingValue(boolean: true)]
        }
        descriptor = try SettingDescriptor(
            id: settingID,
            valueKind: kind,
            upstreamDefault: sourceDefault,
            acceptedOverride: override,
            allowedValues: allowed.isEmpty ? nil : allowed,
            aliases: ["legacy-debug"],
            businessOwner: .accounts,
            scopes: [.account],
            migration: .versionedRevalidation,
            effect: .nextOperation,
            transition: .none,
            requiresExplicitAuthorization: false,
            isSensitive: secret
        )
        let currentValue = secret
            ? try SettingValue(string: "synthetic-secret")
            : SettingValue(boolean: false)
        current = try ConfigSnapshot(
            id: snapshotID,
            scope: scope,
            settings: [
                ConfigurationSetting(
                    identity: SettingIdentity(id: settingID, scope: scope),
                    value: currentValue,
                    businessOwner: .accounts
                )
            ]
        )
    }

    func schema() throws -> SettingSchema {
        try SettingSchema(descriptors: [descriptor])
    }

    func context(
        configurationRevision: ConfigurationRevision? = nil,
        generations: ContextGenerations? = nil,
        deadline: Date? = nil
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: context.operationID,
            scope: scope.identity,
            configurationRevision: configurationRevision ?? snapshotID.revision,
            generations: generations ?? self.generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
