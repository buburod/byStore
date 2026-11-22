import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0006Tests: XCTestCase {
    private let configurationIDs = [
        "SET-004", "SET-007", "SET-008", "SET-009", "SET-010", "SET-011",
        "SET-012", "SET-013", "SET-014", "SET-015", "SET-016", "SET-017",
        "SET-018", "SET-019", "SET-020", "SET-062", "SET-064", "SET-066",
        "SET-067", "SET-068", "SET-078", "SET-103", "SET-114"
    ]

    private let ownerStateIDs = ["SET-104", "SET-105", "SET-106", "SET-107"]
    private let providerListFieldIDs = ["SET-111", "SET-112", "SET-113"]

    func testProviderRegistryCoversScalarLeavesAndSeparatesOwnerAndAggregateState() throws {
        let descriptors = try ProviderSettings.configurationDescriptors()
        XCTAssertEqual(descriptors.map(\.id.rawValue), configurationIDs)

        let registry = try ProviderSettings.configurationRegistry()
        XCTAssertEqual(registry.descriptors.count, 23)
        for rawID in configurationIDs {
            XCTAssertNotNil(registry.descriptor(for: try SettingID(rawID)), rawID)
        }
        for rawID in providerListFieldIDs {
            XCTAssertNil(registry.descriptor(for: try SettingID(rawID)), rawID)
        }

        let ownerDescriptors = try ProviderSettings.ownerStateDescriptors()
        XCTAssertEqual(ownerDescriptors.map(\.id.rawValue), ownerStateIDs)
        XCTAssertEqual(ownerDescriptors.map(\.writer), Array(repeating: .anisette, count: 4))
        XCTAssertEqual(ownerDescriptors.map(\.businessOwner), Array(repeating: .anisette, count: 4))
        XCTAssertTrue(ownerDescriptors.allSatisfy { $0.scopes == [.global] })
        for rawID in ownerStateIDs {
            XCTAssertNil(registry.descriptor(for: try SettingID(rawID)), rawID)
        }

        XCTAssertEqual(descriptors.count + ownerDescriptors.count + providerListFieldIDs.count, 30)
    }

    func testProviderEndpointNormalizerAndUUIDv5GoldenVector() throws {
        let vectors: [(String, String)] = [
            ("HTTPS://Provider.Example:0443/a/%7e/%2f?q=a+b&x=%7e", "https://provider.example/a/~/%2F?q=a+b&x=~"),
            ("https://192.0.2.1", "https://192.0.2.1/"),
            ("https://[2001:0DB8:0:0:0:0:0:1]:443", "https://[2001:db8::1]/"),
            ("wss://provider.example/path//keep/?", "wss://provider.example/path//keep/?"),
            // ADR-029 preserves the presence of an empty query delimiter.
            ("https://provider.example/?", "https://provider.example/?"),
            ("https://provider.example/caf%C3%A9", "https://provider.example/caf%C3%A9"),
            ("https://provider.example/a%3fb?b%2fc", "https://provider.example/a%3Fb?b%2Fc")
        ]
        for (input, expected) in vectors {
            XCTAssertEqual(try ProviderRegistryEndpoint(input).canonicalASCII, expected, input)
        }

        let golden = try ProviderRegistryEndpoint("https://provider.example/")
        XCTAssertEqual(
            ProviderSettings.legacyProviderID(for: golden).uuidString.lowercased(),
            "e918e86e-fae6-5982-819f-aa26e1f31033"
        )
        XCTAssertEqual(
            ProviderSettings.legacyProviderID(for: try ProviderRegistryEndpoint("HTTPS://PROVIDER.EXAMPLE:443")),
            ProviderSettings.legacyProviderID(for: golden)
        )

        let rejected = [
            "https://user:pass@provider.example", "https://provider.example/#", "https://provider.example/#x",
            "http://provider.example", "ftp://provider.example", "https:///path", "https://éxample.org",
            "https://xn--example-ova.org", "https://XN--example-ova.org", "https://xN--example-ova.org",
            "https://good.example.XN--bad", "https://2130706433", "https://127.1", "https://0177.0.0.1",
            "https://0x7f000001", "https://0x7f.0.0.1", "https://1.2.3.4.5", "https://256.1.1.1",
            "https://01.2.3.4", "https://[fe80::1%en0]", "https://[1:2:3]", "https://provider.example:0",
            "https://provider.example:", "https://provider.example:65536", "https://provider.example/a/../b",
            "https://provider.example/%2e%2e/x", "https://provider.example/%", "https://provider.example/%0A",
            "https://provider.example/%5c", "https://provider.example/%FF", "https://provider.example/a b",
            "https://provider.example/a\\b"
        ]
        for input in rejected {
            XCTAssertThrowsError(try ProviderRegistryEndpoint(input), input)
        }
        XCTAssertEqual(String(describing: golden), "ProviderRegistryEndpoint(<redacted>)")
        XCTAssertFalse(String(reflecting: golden).contains("provider.example"))
    }

    func testProviderRegistryIdentityRetentionBoundsDiffAndBridgeCollision() throws {
        let endpoint = try ProviderRegistryEndpoint("https://one.example/path")
        let row = try ProviderRegistryEntry.new(name: "One", endpoint: endpoint)
        let edited = try ProviderRegistryEntry(id: row.id, name: "Renamed", endpoint: endpoint, isHidden: true)
        XCTAssertEqual(edited.bridgedProviderID.rawValue, "registry:\(row.id.uuidString.lowercased())")
        XCTAssertThrowsError(try ProviderRegistrySnapshot(entries: Array(repeating: row, count: 257)))
        XCTAssertThrowsError(try ProviderRegistrySnapshot(entries: [row, try ProviderRegistryEntry.new(name: "Alias", endpoint: endpoint)]))

        let before = try ProviderRegistrySnapshot(entries: [row])
        let after = try ProviderRegistrySnapshot(entries: [edited])
        let diff = ProviderRegistryDiff(from: before, to: after)
        XCTAssertEqual(diff.entries.count, 1)
        XCTAssertEqual(diff.entries[0].id, row.id)
        XCTAssertTrue(diff.entries[0].nameChanged)
        XCTAssertTrue(diff.entries[0].visibilityChanged)
        XCTAssertFalse(diff.entries[0].endpointChanged)
        let rendered = String(describing: diff) + String(reflecting: diff) + String(describing: after)
        XCTAssertFalse(rendered.contains("one.example"))
        XCTAssertFalse(rendered.contains("Renamed"))

        let collision = Set([row.bridgedProviderID])
        XCTAssertThrowsError(try before.validateBridgeCollisions(existingProviderIDs: collision, exactRegistryMappings: [:]))
        XCTAssertNoThrow(try before.validateBridgeCollisions(
            existingProviderIDs: collision, exactRegistryMappings: [row.bridgedProviderID: row.id]
        ))

        let duplicateID = try ProviderRegistryEntry(
            id: row.id, name: "Different endpoint", endpoint: ProviderRegistryEndpoint("https://two.example/")
        )
        XCTAssertThrowsError(try ProviderRegistrySnapshot(entries: [row, duplicateID]))
    }

    func testProviderRegistryUUIDValidationAndCreationProvenance() throws {
        let endpoint = try ProviderRegistryEndpoint("https://provider.example/")
        let nilUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        let nonRFCVariant = UUID(uuid: (0x01, 0, 0, 0, 0, 0, 0, 0, 0x01, 0, 0, 0, 0, 0, 0, 0))

        XCTAssertThrowsError(try ProviderRegistryEntry(id: nilUUID, name: "Nil", endpoint: endpoint))
        XCTAssertThrowsError(try ProviderRegistryEntry(id: nonRFCVariant, name: "Non-RFC", endpoint: endpoint))

        let native = try ProviderRegistryEntry.new(name: "Native", endpoint: endpoint)
        let nativeBytes = withUnsafeBytes(of: native.id.uuid) { Array($0) }
        XCTAssertEqual(nativeBytes[6] >> 4, 4)
        XCTAssertEqual(nativeBytes[8] & 0xC0, 0x80)

        let legacy = ProviderSettings.legacyProviderID(for: endpoint)
        let legacyBytes = withUnsafeBytes(of: legacy.uuid) { Array($0) }
        XCTAssertEqual(legacyBytes[6] >> 4, 5)
        XCTAssertEqual(legacyBytes[8] & 0xC0, 0x80)

        // A restoration/edit path preserves an existing non-nil RFC UUID verbatim. Creation
        // provenance is enforced by `new` and the legacy derivation, not by rewriting stored IDs.
        let historical = UUID(uuid: (0xF4, 0x7A, 0xC1, 0x0B, 0x58, 0xCC, 0x13, 0x72,
                                     0xA5, 0x67, 0x0E, 0x02, 0xB2, 0xC3, 0xD4, 0x79))
        let restored = try ProviderRegistryEntry(id: historical, name: "Restored", endpoint: endpoint)
        XCTAssertEqual(restored.id, historical)
    }

    func testProviderRegistryNamesRejectWhitespaceOnlyAndPreserveValidBytes() throws {
        let endpoint = try ProviderRegistryEndpoint("https://provider.example/")
        let invalidNames = ["", "   ", "\t\n", "\u{00A0}\u{2003}\u{3000}"]
        for name in invalidNames {
            XCTAssertThrowsError(try ProviderRegistryEntry.new(name: name, endpoint: endpoint))
        }

        let padded = "  Provider Name \u{00A0} "
        let paddedEntry = try ProviderRegistryEntry.new(name: padded, endpoint: endpoint)
        XCTAssertEqual(paddedEntry.name, padded, "Validation must not trim or normalize accepted names.")

        let exactly256Bytes = String(repeating: "é", count: 128)
        XCTAssertEqual(exactly256Bytes.utf8.count, ProviderRegistryEntry.maximumNameUTF8Bytes)
        XCTAssertEqual(try ProviderRegistryEntry.new(name: exactly256Bytes, endpoint: endpoint).name, exactly256Bytes)

        let over256Bytes = String(repeating: "é", count: 129)
        XCTAssertEqual(over256Bytes.utf8.count, ProviderRegistryEntry.maximumNameUTF8Bytes + 2)
        XCTAssertThrowsError(try ProviderRegistryEntry.new(name: over256Bytes, endpoint: endpoint))
    }

    func testProviderRegistryImportSourceAndResultBounds() throws {
        XCTAssertEqual(try ProviderSettings.importRegistryJSON(Data("[]".utf8)).snapshot, .empty)

        let exactLimitRows = (0..<ProviderRegistrySnapshot.maximumEntries).map { index in
            "{\"name\":\"Provider \(index)\",\"address\":\"https://p\(index).example/\"}"
        }
        let exactLimit = try ProviderSettings.importRegistryJSON(Data(("[" + exactLimitRows.joined(separator: ",") + "]").utf8))
        XCTAssertEqual(exactLimit.snapshot.entries.count, ProviderRegistrySnapshot.maximumEntries)

        let overLimitRows = exactLimitRows + ["{\"name\":\"Provider 256\",\"address\":\"https://p256.example/\"}"]
        XCTAssertThrowsError(try ProviderSettings.importRegistryJSON(Data(("[" + overLimitRows.joined(separator: ",") + "]").utf8)))

        let duplicateRow = "{\"name\":\"Same\",\"address\":\"https://same.example/\"}"
        let sourceRows = Array(repeating: duplicateRow, count: 1_024)
        let duplicateImport = try ProviderSettings.importRegistryJSON(Data(("[" + sourceRows.joined(separator: ",") + "]").utf8))
        XCTAssertEqual(duplicateImport.snapshot.entries.count, 1)
        XCTAssertEqual(duplicateImport.coalescedIdenticalRows, 1_023)
        let overSourceLimit = Array(repeating: duplicateRow, count: 1_025)
        XCTAssertThrowsError(try ProviderSettings.importRegistryJSON(Data(("[" + overSourceLimit.joined(separator: ",") + "]").utf8)))

        let existingEntry = try ProviderRegistryEntry.new(
            name: "Existing", endpoint: ProviderRegistryEndpoint("https://existing.example/")
        )
        let lastGood = try ProviderRegistrySnapshot(entries: [existingEntry])
        let conflicting = Data(#"[{"name":"First","address":"https://same.example/"},{"name":"Second","address":"https://SAME.example/"}]"#.utf8)
        XCTAssertThrowsError(try ProviderSettings.importRegistryJSON(conflicting, existing: lastGood))
        XCTAssertEqual(lastGood.entries, [existingEntry])

        let oversized = Data((String(repeating: " ", count: 1_048_576) + "[]").utf8)
        XCTAssertThrowsError(try ProviderSettings.importRegistryJSON(oversized, existing: lastGood))
        XCTAssertEqual(lastGood.entries, [existingEntry])
    }

    func testProviderRegistryImportIsAtomicStrictAndReusesExactEndpointIdentity() throws {
        let json = Data(#"{"servers":[{"name":"One","address":"HTTPS://provider.example:443","isHidden":false,"future":{"oda":"opaque"}},{"name":"One","url":"https://PROVIDER.example/","isHidden":false}],"oda":{"inline":"do-not-copy"}}"#.utf8)
        let imported = try ProviderSettings.importRegistryJSON(json)
        XCTAssertEqual(imported.snapshot.entries.count, 1)
        XCTAssertEqual(imported.coalescedIdenticalRows, 1)
        let item = try XCTUnwrap(imported.snapshot.entries.first)
        XCTAssertEqual(item.endpoint.canonicalASCII, "https://provider.example/")
        XCTAssertEqual(item.id, ProviderSettings.legacyProviderID(for: item.endpoint))

        let existingRow = try ProviderRegistryEntry.new(name: "Retained", endpoint: item.endpoint)
        let existing = try ProviderRegistrySnapshot(entries: [existingRow])
        let reused = try ProviderSettings.importRegistryJSON(
            Data(#"[{"name":"One","address":"https://provider.example/"}]"#.utf8), existing: existing
        )
        XCTAssertEqual(reused.snapshot.entries.first?.id, existingRow.id)

        let invalidCandidates = [
            #"[{"name":"A","address":"https://one.example","url":"https://two.example"}]"#,
            #"[{"name":"A","address":"https://one.example"},{"name":"B","address":"https://ONE.example/"}]"#,
            #"[{"name":"A","address":"https://one.example","isHidden":"false"}]"#,
            #"[{"name":"","address":"https://one.example"}]"#,
            #"[{"name":"\u00a0\u2003　","address":"https://one.example"}]"#,
            #"[{"name":"A","address":"https://one.example","address":"https://two.example"}]"#,
            #"[{"name":"A","address":"https://one.example","a\u0064dress":"https://two.example"}]"#,
            #"{"servers":[],"servers":[{"name":"A","address":"https://one.example"}]}"#,
            #"{"servers":[{"name":"A","address":"https://one.example"}],"oda":[],"broken": }"#
        ]
        for candidate in invalidCandidates {
            XCTAssertThrowsError(try ProviderSettings.importRegistryJSON(Data(candidate.utf8)))
        }
        let noRawSource = String(describing: imported) + String(reflecting: imported)
        XCTAssertFalse(noRawSource.contains("opaque"))
        XCTAssertFalse(noRawSource.contains("do-not-copy"))
    }

    func testTypedRegistryUsesGlobalConfigurationCASAndM04DeliveryWithoutActivationClaim() throws {
        let fixture = try ProviderSettingsFixture(global: true)
        let row = try ProviderRegistryEntry.new(
            name: "Test", endpoint: ProviderRegistryEndpoint("https://provider.example/secret-path")
        )
        let candidate = try ProviderRegistrySnapshot(entries: [row])
        let draft = try ConfigDraft(
            scope: fixture.scope, baseSnapshotID: fixture.current.id, context: fixture.context,
            changes: [], providerRegistry: candidate
        )
        let validation = try draft.validate(
            against: fixture.current,
            definitions: Dictionary(uniqueKeysWithValues: try ProviderSettings.configurationDescriptors().map {
                ($0.id, $0.definition)
            }),
            expectedRevision: fixture.current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(validation.isValid)
        XCTAssertEqual(validation.proposedSnapshotID?.revision.rawValue, fixture.current.revision.rawValue + 1)
        XCTAssertEqual(validation.affectedOwners, [.anisette])
        XCTAssertEqual(validation.effects, [.applyLive])
        XCTAssertEqual(validation.providerRegistryCandidate, candidate)
        XCTAssertEqual(validation.providerRegistryDiff?.entries.first?.kind, .inserted)
        let plan = try ChangePlan(id: Self.uuid(9), validation: validation)
        XCTAssertEqual(plan.providerRegistryCandidate, candidate)
        let rendered = String(describing: plan) + String(reflecting: plan)
        XCTAssertFalse(rendered.contains("secret-path"))

        let noOpDraft = try ConfigDraft(
            scope: fixture.scope, baseSnapshotID: fixture.current.id, context: fixture.context,
            changes: [], providerRegistry: .empty
        )
        XCTAssertTrue(try noOpDraft.validate(
            against: fixture.current,
            definitions: [:], expectedRevision: fixture.current.revision.rawValue,
            currentGenerations: fixture.generations, at: fixture.now
        ).isValid)
        XCTAssertThrowsError(try ConfigDraft(
            scope: try ProviderSettingsFixture(global: false).scope,
            baseSnapshotID: try ProviderSettingsFixture(global: false).current.id,
            context: try ProviderSettingsFixture(global: false).context,
            changes: [], providerRegistry: candidate
        ))
    }

    func testDefaultsScopesWritersEffectsAndRestartPoliciesMatchCrosswalk() throws {
        let byID = Dictionary(uniqueKeysWithValues: try ProviderSettings.configurationDescriptors().map { ($0.id.rawValue, $0) })
        for descriptor in byID.values {
            XCTAssertEqual(descriptor.writer, .configuration, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.businessOwner, .anisette, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping, descriptor.id.rawValue)
            XCTAssertFalse(descriptor.definition.transition == .restart, descriptor.id.rawValue)
        }

        let expectedEffects: [String: ConfigurationEffect] = [
            "SET-004": .invalidateGeneration,
            "SET-007": .applyLive,
            "SET-008": .invalidateGeneration,
            "SET-009": .invalidateGeneration,
            "SET-010": .nextOperation,
            "SET-011": .none,
            "SET-012": .invalidateGeneration,
            "SET-013": .invalidateGeneration,
            "SET-014": .invalidateGeneration,
            "SET-015": .invalidateGeneration,
            "SET-016": .invalidateGeneration,
            "SET-017": .invalidateGeneration,
            "SET-018": .invalidateGeneration,
            "SET-019": .invalidateGeneration,
            "SET-020": .invalidateGeneration,
            "SET-062": .applyLive,
            "SET-064": .applyLive,
            "SET-066": .none,
            "SET-067": .invalidateGeneration,
            "SET-068": .invalidateGeneration,
            "SET-078": .applyLive,
            "SET-103": .applyLive,
            "SET-114": .invalidateGeneration
        ]
        XCTAssertEqual(Set(expectedEffects.keys), Set(byID.keys))
        for (rawID, effect) in expectedEffects {
            XCTAssertEqual(byID[rawID]?.definition.effect, effect, rawID)
            let transition: ConfigurationTransitionRequirement = effect == .invalidateGeneration ? .drain : .none
            XCTAssertEqual(byID[rawID]?.definition.transition, transition, rawID)
        }

        for rawID in ["SET-004", "SET-007", "SET-008", "SET-009", "SET-011", "SET-012", "SET-013",
                      "SET-014", "SET-015", "SET-016", "SET-017", "SET-018", "SET-019", "SET-020",
                      "SET-062", "SET-064", "SET-066", "SET-067", "SET-068", "SET-078"] {
            XCTAssertEqual(byID[rawID]?.scopes, [.accountProvider], rawID)
        }
        for rawID in ["SET-010", "SET-103"] {
            XCTAssertEqual(byID[rawID]?.scopes, [.global], rawID)
        }

        XCTAssertEqual(byID["SET-004"]?.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(byID["SET-009"]?.upstreamDefault, .value(try SettingValue(string: "https://ani.sidestore.io")))
        XCTAssertEqual(byID["SET-010"]?.upstreamDefault, .value(try SettingValue(string: "https://servers.sidestore.io/servers.json")))
        XCTAssertEqual(byID["SET-011"]?.upstreamDefault, .value(try SettingValue(stringList: [])))
        XCTAssertEqual(byID["SET-062"]?.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(byID["SET-064"]?.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(byID["SET-066"]?.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(byID["SET-067"]?.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(byID["SET-068"]?.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(byID["SET-068"]?.acceptedOverride, .value(SettingValue(boolean: false)))
        XCTAssertEqual(byID["SET-068"]?.defaultOrigin, .acceptedByStoreOverride)
        XCTAssertEqual(byID["SET-078"]?.upstreamDefault, .absent)
        XCTAssertEqual(byID["SET-103"]?.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(byID["SET-114"]?.upstreamDefault, .value(SettingValue(stringMap: try SettingStringMap(entries: []))))

        XCTAssertEqual(byID["SET-011"]?.definition.effect, ConfigurationEffect.none)
        XCTAssertEqual(byID["SET-011"]?.definition.transition, ConfigurationTransitionRequirement.none)
        XCTAssertEqual(byID["SET-066"]?.definition.effect, ConfigurationEffect.none)
        XCTAssertEqual(byID["SET-066"]?.definition.transition, ConfigurationTransitionRequirement.none)
        XCTAssertEqual(byID["SET-007"]?.definition.effect, .applyLive)
        XCTAssertEqual(byID["SET-007"]?.definition.transition, ConfigurationTransitionRequirement.none)
        XCTAssertEqual(byID["SET-008"]?.definition.effect, .invalidateGeneration)
        XCTAssertEqual(byID["SET-008"]?.definition.transition, .drain)
        XCTAssertEqual(byID["SET-068"]?.definition.effect, .invalidateGeneration)
        XCTAssertEqual(byID["SET-068"]?.definition.transition, .drain)
        XCTAssertEqual(byID["SET-010"]?.definition.effect, .nextOperation)
        XCTAssertEqual(byID["SET-010"]?.definition.transition, ConfigurationTransitionRequirement.none)
        XCTAssertEqual(byID["SET-062"]?.definition.effect, .applyLive)
        XCTAssertEqual(byID["SET-064"]?.definition.effect, .applyLive)
        XCTAssertEqual(byID["SET-103"]?.definition.effect, .applyLive)
        XCTAssertEqual(byID["SET-114"]?.definition.effect, .invalidateGeneration)

        XCTAssertEqual(try ProviderSettings.ownerStateDescriptors().map(\.upstreamDefault), [
            .absent,
            .value(try SettingValue(decimal: 0)),
            .value(SettingValue(boolean: false)),
            .value(try SettingValue(decimal: 0))
        ])
    }

    func testEveryConfigurationSettingAcceptsItsTypedValueAndPreservesLastGoodSnapshot() throws {
        let registry = try ProviderSettings.configurationRegistry()
        for rawID in configurationIDs {
            let descriptor = try XCTUnwrap(registry.descriptor(for: SettingID(rawID)))
            let fixture = try ProviderSettingsFixture(global: descriptor.scopes.contains(.global))
            let value = try Self.validValue(for: rawID)
            let result = try fixture.validate([
                SettingCandidateEntry(
                    identifier: rawID,
                    value: SettingCandidateValue(settingValue: value)
                )
            ])

            XCTAssertTrue(result.isValid, rawID)
            XCTAssertNotNil(result.proposedSnapshot?.setting(try SettingID(rawID)), rawID)
            XCTAssertEqual(result.proposedSnapshotID?.revision.rawValue, fixture.current.revision.rawValue + 1, rawID)
            XCTAssertEqual(fixture.current.settings, [], rawID)
            XCTAssertEqual(fixture.current.revision.rawValue, 4, rawID)
        }
    }

    func testEveryScalarConfigurationSettingMigratesItsExactAliasDeterministically() throws {
        let descriptors = try ProviderSettings.configurationDescriptors()
        let fixture = try ProviderSettingsFixture(global: false)
        let global = try SettingScope(installationID: fixture.installationID)
        let entries = try descriptors.map { descriptor in
            try ProviderLegacySettingEntry(
                key: try XCTUnwrap(descriptor.aliases.first),
                value: Self.validValue(for: descriptor.id.rawValue)
            )
        }

        let first = try ProviderSettings.migrateConfiguration(
            entries,
            sourceSchema: .unversionedUserDefaults,
            globalScope: global,
            accountProviderScope: fixture.scope
        )
        let second = try ProviderSettings.migrateConfiguration(
            Array(entries.reversed()),
            sourceSchema: .unversionedUserDefaults,
            globalScope: global,
            accountProviderScope: fixture.scope
        )

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.settings.map(\.identity.id.rawValue).sorted(), configurationIDs.sorted())
        XCTAssertTrue(first.unconsumedLegacyKeys.isEmpty)
    }

    func testWrongTypesAndInvalidProviderValuesRejectWholeCandidate() throws {
        let registry = try ProviderSettings.configurationRegistry()
        for rawID in configurationIDs {
            let descriptor = try XCTUnwrap(registry.descriptor(for: SettingID(rawID)))
            let fixture = try ProviderSettingsFixture(global: descriptor.scopes.contains(.global))
            let wrongValue: SettingValue = descriptor.valueKind == .boolean
                ? try SettingValue(string: "true")
                : SettingValue(boolean: true)
            let result = try fixture.validate([
                SettingCandidateEntry(identifier: rawID, value: SettingCandidateValue(settingValue: wrongValue))
            ])
            XCTAssertFalse(result.isValid, rawID)
            XCTAssertNil(result.proposedSnapshot, rawID)
            XCTAssertTrue(result.normalizedChanges.isEmpty, rawID)
            XCTAssertEqual(fixture.current.settings, [], rawID)
        }

        let invalidValues: [(String, SettingValue)] = [
            ("SET-007", try SettingValue(string: "http://provider.example")),
            ("SET-008", try SettingValue(string: "https://user:password@provider.example")),
            ("SET-009", try SettingValue(string: "https://provider.example/#fragment")),
            ("SET-010", try SettingValue(string: "file:///tmp/registry.json")),
            ("SET-012", try SettingValue(string: "")),
            ("SET-014", try SettingValue(string: "not-a-uuid")),
            ("SET-015", try SettingValue(string: String(repeating: "x", count: 64))),
            ("SET-016", try SettingValue(string: "not-a-locale")),
            ("SET-017", try SettingValue(string: "not-a-time-zone")),
            ("SET-020", try SettingValue(string: "4294967296"))
        ]
        for (rawID, value) in invalidValues {
            let descriptor = try XCTUnwrap(registry.descriptor(for: SettingID(rawID)))
            let fixture = try ProviderSettingsFixture(global: descriptor.scopes.contains(.global))
            let result = try fixture.validate([
                SettingCandidateEntry(identifier: rawID, value: SettingCandidateValue(settingValue: value))
            ])
            XCTAssertFalse(result.isValid, rawID)
            XCTAssertNil(result.proposedSnapshot, rawID)
            XCTAssertEqual(fixture.current.settings, [], rawID)
        }
    }

    func testHeaderMetadataIsBoundedAllowlistedAndRejectsAliasConflicts() throws {
        let validMap = try SettingValue(stringMap: SettingStringMap(entries: [
            SettingMapEntry(key: "client_info", value: "client"),
            SettingMapEntry(key: "customLocale", value: "en_US"),
            SettingMapEntry(key: "User-Agent", value: "agent")
        ]))
        XCTAssertNoThrow(try SettingValueConstraint.anisetteServerHeaderMetadata.normalize(validMap))

        let arbitraryHeader = try SettingValue(stringMap: SettingStringMap(entries: [
            SettingMapEntry(key: "Authorization", value: "Bearer private-token")
        ]))
        XCTAssertThrowsError(try SettingValueConstraint.anisetteServerHeaderMetadata.normalize(arbitraryHeader))

        let duplicateAliases = try SettingValue(stringMap: SettingStringMap(entries: [
            SettingMapEntry(key: "client_info", value: "first"),
            SettingMapEntry(key: "clientInfo", value: "second")
        ]))
        XCTAssertThrowsError(try SettingValueConstraint.anisetteServerHeaderMetadata.normalize(duplicateAliases))
    }

    func testConfigurationMigrationIsExactDeterministicAndRetainsUnknownKeysOnly() throws {
        let fixture = try ProviderSettingsFixture(global: false)
        let global = try SettingScope(installationID: fixture.installationID)
        let first = [
            try ProviderLegacySettingEntry(key: "menuAnisetteURL", value: SettingValue(string: "https://one.example")),
            try ProviderLegacySettingEntry(key: "textServer", value: SettingValue(boolean: true)),
            try ProviderLegacySettingEntry(key: "unmapped-private-key", value: SettingValue(string: "owner-private-value"))
        ]
        let second = Array(first.reversed())
        let migratedA = try ProviderSettings.migrateConfiguration(
            first,
            sourceSchema: .unversionedUserDefaults,
            globalScope: global,
            accountProviderScope: fixture.scope
        )
        let migratedB = try ProviderSettings.migrateConfiguration(
            second,
            sourceSchema: .unversionedUserDefaults,
            globalScope: global,
            accountProviderScope: fixture.scope
        )
        XCTAssertEqual(migratedA, migratedB)
        XCTAssertEqual(migratedA.schemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(migratedA.settings.map { $0.identity.id.rawValue }, ["SET-004", "SET-009"])
        XCTAssertEqual(migratedA.settings.first?.identity.scope, fixture.scope)
        XCTAssertEqual(migratedA.unconsumedLegacyKeys, ["unmapped-private-key"])
        for output in [String(describing: migratedA), String(reflecting: migratedA), String(describing: first[2])] {
            XCTAssertFalse(output.contains("owner-private-value"))
        }

        let caseVariant = try ProviderSettings.migrateConfiguration(
            [try ProviderLegacySettingEntry(key: "TextServer", value: SettingValue(boolean: true))],
            sourceSchema: .unversionedUserDefaults,
            globalScope: global,
            accountProviderScope: fixture.scope
        )
        XCTAssertTrue(caseVariant.settings.isEmpty)
        XCTAssertEqual(caseVariant.unconsumedLegacyKeys, ["TextServer"])
    }

    func testProviderListFieldsAreNotPartiallyImportedAsIndependentGlobalSettings() throws {
        let fixture = try ProviderSettingsFixture(global: false)
        let global = try SettingScope(installationID: fixture.installationID)
        let entries = [
            try ProviderLegacySettingEntry(key: "name", value: SettingValue(string: "Remote provider")),
            try ProviderLegacySettingEntry(key: "address", value: SettingValue(string: "https://provider.example/ani")),
            try ProviderLegacySettingEntry(key: "isHidden", value: SettingValue(boolean: false))
        ]

        let migration = try ProviderSettings.migrateConfiguration(
            entries,
            sourceSchema: .unversionedUserDefaults,
            globalScope: global,
            accountProviderScope: fixture.scope
        )

        XCTAssertTrue(migration.settings.isEmpty)
        XCTAssertEqual(migration.unconsumedLegacyKeys, ["address", "isHidden", "name"])
        XCTAssertFalse(String(describing: migration).contains("Remote provider"))
        XCTAssertFalse(String(reflecting: migration).contains("provider.example"))
        XCTAssertFalse(String(reflecting: migration).contains("https://provider.example/ani"))
    }

    func testMigrationRejectsDuplicatesWrongTypesInvalidScopesAndUnsupportedVersions() throws {
        let fixture = try ProviderSettingsFixture(global: false)
        let global = try SettingScope(installationID: fixture.installationID)
        let duplicate = try ProviderLegacySettingEntry(key: "textServer", value: SettingValue(boolean: true))
        XCTAssertThrowsError(try ProviderSettings.migrateConfiguration(
            [duplicate, duplicate], sourceSchema: .unversionedUserDefaults,
            globalScope: global, accountProviderScope: fixture.scope
        ))
        XCTAssertThrowsError(try ProviderSettings.migrateConfiguration(
            [try ProviderLegacySettingEntry(key: "textServer", value: SettingValue(string: "true"))],
            sourceSchema: .unversionedUserDefaults,
            globalScope: global,
            accountProviderScope: fixture.scope
        ))
        XCTAssertThrowsError(try ProviderSettings.migrateConfiguration(
            [], sourceSchema: .version(2), globalScope: global, accountProviderScope: fixture.scope
        ))
        let differentInstallation = try SettingScope(installationID: InstallationID(rawValue: Self.uuid(9)))
        XCTAssertThrowsError(try ProviderSettings.migrateConfiguration(
            [], sourceSchema: .unversionedUserDefaults,
            globalScope: differentInstallation,
            accountProviderScope: fixture.scope
        ))

        let aliasValue = try ProviderLegacySettingEntry(key: "customAnisetteURL", value: SettingValue(string: "http://insecure.example"))
        XCTAssertThrowsError(try ProviderSettings.migrateConfiguration(
            [aliasValue], sourceSchema: .unversionedUserDefaults,
            globalScope: global, accountProviderScope: fixture.scope
        ))
    }

    func testM04OwnerStateMigrationIsSeparateBoundedAndRejectsFutureOrMalformedTimes() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let entries = [
            try ProviderLegacySettingEntry(key: "AnisetteServersManager.importedFileName", value: SettingValue(string: "servers.json")),
            try ProviderLegacySettingEntry(key: "AnisetteServersManager.lastDailySyncTimestamp", value: SettingValue(decimal: 1_700_000_000)),
            try ProviderLegacySettingEntry(key: "AnisetteServersManager.lastDailySyncSuccess", value: SettingValue(boolean: true)),
            try ProviderLegacySettingEntry(key: "AnisetteServersManager.lastFailureSyncTimestamp", value: SettingValue(decimal: 0)),
            try ProviderLegacySettingEntry(key: "unknown", value: SettingValue(string: "do-not-copy"))
        ]
        let migration = try ProviderSettings.migrateOwnerState(entries, sourceSchema: .version(1), at: now)
        XCTAssertEqual(migration.schemaVersion, 1)
        XCTAssertEqual(migration.state.importedFileName, "servers.json")
        XCTAssertEqual(migration.state.lastDailySyncTimestamp, 1_700_000_000)
        XCTAssertTrue(migration.state.lastDailySyncSuccess)
        XCTAssertEqual(migration.state.lastFailureSyncTimestamp, 0)
        XCTAssertEqual(migration.unconsumedLegacyKeys, ["unknown"])
        XCTAssertFalse(String(describing: migration).contains("do-not-copy"))

        let future = try ProviderLegacySettingEntry(
            key: "AnisetteServersManager.lastDailySyncTimestamp",
            value: SettingValue(decimal: now.timeIntervalSince1970 + 1)
        )
        XCTAssertThrowsError(try ProviderSettings.migrateOwnerState([future], sourceSchema: .unversionedUserDefaults, at: now))
        let negative = try ProviderLegacySettingEntry(
            key: "AnisetteServersManager.lastFailureSyncTimestamp",
            value: SettingValue(decimal: -1)
        )
        XCTAssertThrowsError(try ProviderSettings.migrateOwnerState([negative], sourceSchema: .unversionedUserDefaults, at: now))
        XCTAssertThrowsError(try ProviderSettings.migrateOwnerState([], sourceSchema: .version(99), at: now))
    }

    func testWrongScopeStaleGenerationDeadlineCancellationAndWholeCandidateRejection() async throws {
        let accountFixture = try ProviderSettingsFixture(global: false)
        let valid = try SettingCandidateEntry(identifier: "textServer", value: .boolean(true))
        let wrongScopeFixture = try ProviderSettingsFixture(global: true)
        let wrongScope = try wrongScopeFixture.validate([valid])
        XCTAssertFalse(wrongScope.isValid)
        XCTAssertTrue(wrongScope.issues.contains { $0.code == .wrongScope })

        let mixed = try accountFixture.validate([
            valid,
            SettingCandidateEntry(identifier: "unknown-setting", value: .boolean(false))
        ])
        XCTAssertFalse(mixed.isValid)
        XCTAssertNil(mixed.proposedSnapshot)
        XCTAssertTrue(mixed.normalizedChanges.isEmpty)
        XCTAssertEqual(accountFixture.current.settings, [])
        XCTAssertEqual(accountFixture.current.revision.rawValue, 4)

        let candidate = try accountFixture.candidate([valid])
        XCTAssertThrowsError(try accountFixture.schema.validate(
            candidate, against: accountFixture.current, expectedRevision: 3,
            currentGenerations: accountFixture.generations, at: accountFixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try accountFixture.schema.validate(
            candidate, against: accountFixture.current, expectedRevision: 4,
            currentGenerations: ContextGenerations(account: AccountGeneration(rawValue: 99)),
            at: accountFixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let expired = try accountFixture.candidate([valid], deadline: accountFixture.now)
        XCTAssertThrowsError(try accountFixture.schema.validate(
            expired, against: accountFixture.current, currentGenerations: accountFixture.generations,
            at: accountFixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try accountFixture.schema.validate(
                candidate, against: accountFixture.current,
                currentGenerations: accountFixture.generations, at: accountFixture.now
            )
        }
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
        XCTAssertEqual(accountFixture.current.revision.rawValue, 4)
        XCTAssertEqual(accountFixture.current.settings, [])
    }

    func testOwnerTransitionRequestUsesExactValidatedEffectAndNeverClaimsExecution() throws {
        let fixture = try ProviderSettingsFixture(global: false)
        let result = try fixture.validate([
            SettingCandidateEntry(identifier: "customAnisetteURL", value: .string("https://custom.example/ani"))
        ])
        XCTAssertTrue(result.isValid)
        let descriptor = try XCTUnwrap(ProviderSettings.configurationRegistry().descriptor(for: SettingID("SET-008")))
        let request = try ConfigurationOwnerChangeRequest(
            idempotencyKey: Self.uuid(8),
            owner: descriptor.businessOwner,
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            targetSnapshotID: try XCTUnwrap(result.proposedSnapshotID),
            context: fixture.context,
            changes: result.normalizedChanges,
            effects: [descriptor.definition.effect],
            transitions: [descriptor.definition.transition]
        )
        XCTAssertEqual(request.owner, .anisette)
        XCTAssertEqual(request.scope, fixture.scope)
        XCTAssertEqual(request.effects, [.invalidateGeneration])
        XCTAssertEqual(request.transitions, [.drain])
        XCTAssertEqual(request.changes, result.normalizedChanges)
        XCTAssertFalse(String(describing: request).contains("custom.example"))
        XCTAssertFalse(String(reflecting: request).contains("custom.example"))
        // The request contains owner-authorized transition intent only; no provider was contacted.
    }

    func testSensitiveProviderValuesAndMigrationDiagnosticsAreRedacted() throws {
        let secret = "sensitive-anisette-client-info"
        let entry = try ProviderLegacySettingEntry(key: "customAnisetteClientInfo", value: SettingValue(string: secret))
        let migration = try ProviderSettings.migrateConfiguration(
            [entry], sourceSchema: .unversionedUserDefaults,
            globalScope: try SettingScope(installationID: InstallationID(rawValue: Self.uuid(1))),
            accountProviderScope: try ProviderSettingsFixture(global: false).scope
        )
        let rendered = [
            String(describing: entry), String(reflecting: entry),
            String(describing: migration), String(reflecting: migration),
            String(describing: migration.settings[0]), String(reflecting: migration.settings[0]),
            String(describing: migration.settings[0].value), String(reflecting: migration.settings[0].value)
        ].joined(separator: " ")
        XCTAssertFalse(rendered.contains(secret))
        XCTAssertTrue(try XCTUnwrap(ProviderSettings.configurationRegistry().descriptor(for: SettingID("SET-012"))).isSensitive)
        XCTAssertTrue(try XCTUnwrap(ProviderSettings.configurationRegistry().descriptor(for: SettingID("SET-114"))).isSensitive)
    }

    func testSendableAndRedactedDomainValuesRemainImmutable() throws {
        requireSendable(ProviderLegacySettingEntry.self)
        requireSendable(ProviderSettingsSourceSchema.self)
        requireSendable(ProviderSettingsMigration.self)
        requireSendable(ProviderOwnerState.self)
        requireSendable(ProviderOwnerStateMigration.self)
        requireSendable(SettingDescriptorRegistry.self)
        requireSendable(ProviderRegistryEndpoint.self)
        requireSendable(ProviderRegistryEntry.self)
        requireSendable(ProviderRegistrySnapshot.self)
        requireSendable(ProviderRegistryDiff.self)
        requireSendable(ProviderRegistryImportResult.self)

        let secret = try SettingValue(string: "private-provider-value")
        let entry = try ProviderLegacySettingEntry(key: "customAnisetteClientInfo", value: secret)
        XCTAssertFalse(String(describing: entry).contains("private-provider-value"))
        XCTAssertFalse(String(reflecting: entry).contains("private-provider-value"))
        XCTAssertFalse(String(describing: secret).contains("private-provider-value"))
    }

    private static func validValue(for rawID: String) throws -> SettingValue {
        switch rawID {
        case "SET-004", "SET-062", "SET-064", "SET-066", "SET-067", "SET-068", "SET-103":
            return SettingValue(boolean: false)
        case "SET-007", "SET-008", "SET-009", "SET-010", "SET-078":
            return try SettingValue(string: "https://provider.example/anisette")
        case "SET-011":
            return try SettingValue(stringList: ["https://provider.example/anisette"])
        case "SET-012", "SET-013", "SET-018", "SET-019":
            return try SettingValue(string: "valid-test-value")
        case "SET-014":
            return try SettingValue(string: "0B8B8E5F-90CB-4A34-89D6-838484F56E01")
        case "SET-015":
            return try SettingValue(string: String(repeating: "a", count: 64))
        case "SET-016":
            return try SettingValue(string: "en_US")
        case "SET-017":
            return try SettingValue(string: "UTC")
        case "SET-020":
            return try SettingValue(string: "12345")
        case "SET-114":
            return SettingValue(stringMap: try SettingStringMap(entries: [
                SettingMapEntry(key: "client_info", value: "client")
            ]))
        default:
            throw NSError(domain: "BSTCFG0006Tests", code: 1)
        }
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}

private struct ProviderSettingsFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let installationID: InstallationID
    let scope: SettingScope
    let generations: ContextGenerations
    let context: FrozenContext
    let current: ConfigSnapshot
    let schema: SettingSchema

    init(global: Bool) throws {
        installationID = InstallationID(rawValue: Self.uuid(1))
        if global {
            scope = try SettingScope(installationID: installationID)
            generations = ContextGenerations()
        } else {
            scope = try SettingScope(
                installationID: installationID,
                accountID: AccountID(rawValue: Self.uuid(2)),
                providerID: ProviderID(rawValue: Self.uuid(3).uuidString.lowercased())
            )
            generations = ContextGenerations(account: AccountGeneration(rawValue: 5))
        }
        let revision = ConfigurationRevision(rawValue: 4)
        current = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: SettingSchema.v1Version, revision: revision),
            scope: scope,
            settings: []
        )
        context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(4)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
        schema = try SettingSchema(registry: ProviderSettings.configurationRegistry())
    }

    func candidate(_ entries: [SettingCandidateEntry], deadline: Date? = nil) throws -> ConfigurationCandidate {
        let candidateContext = try FrozenContext(
            operationID: context.operationID,
            scope: scope.identity,
            configurationRevision: current.revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
        return try ConfigurationCandidate(
            scope: scope,
            baseSnapshotID: current.id,
            context: candidateContext,
            entries: entries
        )
    }

    func validate(_ entries: [SettingCandidateEntry]) throws -> SettingSchemaValidation {
        try schema.validate(
            candidate(entries), against: current, expectedRevision: current.revision.rawValue,
            currentGenerations: generations, at: now
        )
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
