import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0009Tests: XCTestCase {
    func testRegistryOwnsOnlyM02DevicePreferencesAndKeepsOwnerAndSessionStateSeparate() throws {
        let configuration = try M10Settings.configurationDescriptors()
        let ownerState = try M10Settings.ownerStateDescriptors()
        XCTAssertEqual(Set(configuration.map { $0.id.rawValue }), Set([
            "SET-024", "SET-025", "SET-026", "SET-028", "SET-032", "SET-057", "SET-058",
            "SET-060", "SET-090", "SET-094", "SET-095", "SET-096", "SET-097", "SET-098"
        ]))
        XCTAssertEqual(Set(ownerState.map { $0.id.rawValue }), Set(["SET-027", "SET-059", "SET-070"]))
        XCTAssertEqual(configuration.count + ownerState.count + 3, 20)

        for descriptor in configuration {
            XCTAssertEqual(descriptor.businessOwner, .deviceConnectivity, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.writer, .configuration, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.scopes, [.device], descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.effect, .ownerManaged, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.transition, .drain, descriptor.id.rawValue)
            XCTAssertTrue(descriptor.definition.requiresExplicitAuthorization, descriptor.id.rawValue)
        }
        for descriptor in ownerState {
            XCTAssertEqual(descriptor.businessOwner, .deviceConnectivity, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.writer, .deviceConnectivity, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.effect, .none, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.transition, .none, descriptor.id.rawValue)
            XCTAssertEqual(descriptor.definition.migration, .ownerReconstruction, descriptor.id.rawValue)
        }

        let session = try M10WirelessPairingSessionOptions()
        XCTAssertEqual(session.dialogMode, .server)
        XCTAssertNil(session.selectedServerInterfaceID)
        XCTAssertEqual(session.selectedEndpointOption, .configuredFallback)
        XCTAssertFalse(configuration.contains { ["SET-135", "SET-136", "SET-137"].contains($0.id.rawValue) })
    }

    func testDefaultsProduceTypedDeviceProjectionWithoutPersistingSyntheticValues() throws {
        let fixture = try M10SettingsFixture()
        let current = try fixture.snapshot(revision: 11)
        let result = try fixture.schema.validate(
            fixture.candidate(against: current, entries: []),
            against: current,
            expectedRevision: 11,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        XCTAssertTrue(current.settings.isEmpty)
        XCTAssertTrue(result.normalizedChanges.isEmpty)
        let projection = try M10DeviceConnectivityConfiguration(
            snapshot: try XCTUnwrap(result.proposedSnapshot),
            expectedScope: fixture.deviceScope,
            expectedRevision: ConfigurationRevision(rawValue: 12)
        )
        XCTAssertEqual(projection.revision.rawValue, 12)
        XCTAssertFalse(projection.isEMPForWireGuardEnabled)
        XCTAssertEqual(projection.gatewayBackendPreference, .idevice)
        XCTAssertNil(projection.remotePairingPortOverride)
        XCTAssertTrue(projection.isAutomaticRemotePairingRetryEnabled)
        XCTAssertEqual(projection.deviceProbeTimeoutMilliseconds, 250)
        XCTAssertFalse(projection.isBackendHotswapPreferred)
        XCTAssertTrue(projection.pairingFileEditSuppressions.value.entries.isEmpty)
        XCTAssertNil(projection.preferredPairingProtocol)
        XCTAssertFalse(projection.acceptsIPv6ConnectionConfiguration)
        XCTAssertTrue(projection.prefersLocalVPNPath)
        XCTAssertNil(projection.tunnelOverridePeerAddress)
        XCTAssertNil(projection.remoteServerAddress)
        XCTAssertEqual(projection.effectiveRemoteServerAddress.value, "10.7.0.1")
        XCTAssertNil(projection.wireGuardServerHost)
        XCTAssertEqual(projection.effectiveWireGuardServerHost.value, "127.0.0.1")
        XCTAssertNil(projection.wireGuardServerPort)
        XCTAssertEqual(projection.effectiveWireGuardServerPort, 51_820)

        let timeout = try XCTUnwrap(try M10Settings.configurationDescriptors().first {
            $0.id.rawValue == "SET-032"
        })
        XCTAssertEqual(timeout.upstreamDefault, .absent)
        XCTAssertEqual(timeout.acceptedOverride, .value(SettingValue(integer: 250)))
        XCTAssertEqual(timeout.defaultOrigin, .acceptedByStoreOverride)
        XCTAssertEqual(try XCTUnwrap(try M10Settings.configurationDescriptors().first {
            $0.id.rawValue == "SET-025"
        }).defaultOrigin, .upstream)
    }

    func testAllPreferenceLeavesAcceptTypedValuesAndAliasCandidatesNormalize() throws {
        let fixture = try M10SettingsFixture()
        let current = try fixture.snapshot(revision: 3)
        let digest = String(repeating: "A", count: 64)
        let entries: [SettingCandidateEntry] = [
            try .init(identifier: "enableEMPforWireguard", value: .boolean(true)),
            try .init(identifier: "minimuxerGatewayBackend", value: .string("libimobiledevice")),
            try .init(identifier: "remotePairingPortOverride", value: .integer(62_078)),
            try .init(identifier: "isAutoRetryRemotePairingPortEnabled", value: .boolean(false)),
            try .init(identifier: "deviceProbeTimeoutOverride", value: .integer(10_000)),
            try .init(identifier: "isMinimuxerBackendHotswapEnabled", value: .boolean(true)),
            try .init(identifier: "pairingFileEditSuppressedSHAs", value: .stringMap([digest: "true"])),
            try .init(identifier: "preferredPairingProtocol", value: .string("unknown")),
            try .init(identifier: "acceptIPv6ConnectionConfig", value: .boolean(true)),
            try .init(identifier: "useLocalVPN", value: .boolean(false)),
            try .init(identifier: "TunnelOverridePeerIp", value: .string("2001:db8::1/128")),
            try .init(identifier: "RemoteServerIp", value: .string("2001:db8::2")),
            try .init(identifier: "WireGuardServerHost", value: .string("::1")),
            try .init(identifier: "WireGuardServerPort", value: .integer(65_535))
        ]
        let result = try fixture.schema.validate(
            fixture.candidate(against: current, entries: entries),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(result.isValid, "\(result.issues)")
        XCTAssertEqual(result.normalizedChanges.count, 14)
        let projection = try M10DeviceConnectivityConfiguration(
            snapshot: try XCTUnwrap(result.proposedSnapshot),
            expectedScope: fixture.deviceScope
        )
        XCTAssertTrue(projection.isEMPForWireGuardEnabled)
        XCTAssertEqual(projection.gatewayBackendPreference, .libimobiledevice)
        XCTAssertEqual(projection.remotePairingPortOverride, 62_078)
        XCTAssertFalse(projection.isAutomaticRemotePairingRetryEnabled)
        XCTAssertEqual(projection.deviceProbeTimeoutMilliseconds, 10_000)
        XCTAssertTrue(projection.isBackendHotswapPreferred)
        XCTAssertTrue(projection.pairingFileEditSuppressions.suppressesWarning(forContentSHA256: digest))
        XCTAssertEqual(projection.preferredPairingProtocol, .unknown)
        XCTAssertNil(projection.preferredPairingProtocol?.deviceProtocol)
        XCTAssertTrue(projection.acceptsIPv6ConnectionConfiguration)
        XCTAssertFalse(projection.prefersLocalVPNPath)
        XCTAssertEqual(projection.tunnelOverridePeerAddress?.value, "2001:db8::1/128")
        XCTAssertEqual(projection.remoteServerAddress?.value, "2001:db8::2")
        XCTAssertEqual(projection.wireGuardServerHost?.value, "::1")
        XCTAssertEqual(projection.wireGuardServerPort, 65_535)
        XCTAssertEqual(
            projection.pairingFileEditSuppressions.value.entries.first?.key,
            digest.lowercased()
        )
    }

    func testTypedBoundsUnsupportedValuesAndWrongTypesRejectWholeCandidate() throws {
        let fixture = try M10SettingsFixture()
        let current = try fixture.snapshot(revision: 8, values: [
            "SET-024": SettingValue(boolean: false),
            "SET-032": SettingValue(integer: 250),
            "SET-096": SettingValue(string: "10.7.0.9")
        ])
        let invalidCandidates: [[SettingCandidateEntry]] = [
            [try .init(identifier: "SET-032", value: .integer(49))],
            [try .init(identifier: "SET-032", value: .integer(10_001))],
            [try .init(identifier: "SET-026", value: .integer(65_536))],
            [try .init(identifier: "SET-098", value: .integer(0))],
            [try .init(identifier: "SET-098", value: .integer(65_536))],
            [try .init(identifier: "SET-025", value: .string("unknown-backend"))],
            [try .init(identifier: "SET-096", value: .string("example.invalid"))],
            [try .init(identifier: "SET-096", value: .string("2001:db8::1/64"))],
            [try .init(identifier: "SET-097", value: .string("192.168.1.4"))],
            [try .init(identifier: "SET-058", value: .stringMap(["not-a-sha": "true"]))],
            [try .init(identifier: "SET-058", value: .stringMap([String(repeating: "z", count: 64): "true"]))],
            [try .init(identifier: "SET-024", value: .string("true"))],
            [try .init(identifier: "SET-999", value: .boolean(true))],
            [
                try .init(identifier: "SET-024", value: .boolean(true)),
                try .init(identifier: "enableEMPforWireguard", value: .boolean(false))
            ]
        ]

        for entries in invalidCandidates {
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
            XCTAssertEqual(current.setting(try SettingID("SET-024"))?.value.booleanValue, false)
            XCTAssertEqual(current.setting(try SettingID("SET-032"))?.value.integerValue, 250)
            XCTAssertEqual(current.setting(try SettingID("SET-096"))?.value.stringValue, "10.7.0.9")
        }
    }

    func testIPv6GateRejectsTheWholeCandidateBeforeM02CanCommitIt() throws {
        let fixture = try M10SettingsFixture()
        let current = try fixture.snapshot(revision: 2)
        let disabledGate = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try .init(identifier: "SET-095", value: .string("2001:db8::/64")),
                try .init(identifier: "SET-096", value: .string("2001:db8::9")),
                try .init(identifier: "SET-097", value: .string("::1"))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(disabledGate.isValid)
        XCTAssertNil(disabledGate.proposedSnapshot)
        XCTAssertTrue(disabledGate.normalizedChanges.isEmpty)
        XCTAssertTrue(disabledGate.issues.contains {
            $0.code == .valueNotAllowed && $0.settingID?.rawValue == "SET-096"
        })
        XCTAssertEqual(
            Set(disabledGate.issues.compactMap { $0.settingID?.rawValue }),
            Set(["SET-095", "SET-096", "SET-097"])
        )

        let forgedSavedSnapshot = try fixture.snapshot(revision: 3, values: [
            "SET-096": SettingValue(string: "2001:db8::9")
        ])
        XCTAssertThrowsError(try M10DeviceConnectivityConfiguration(
            snapshot: forgedSavedSnapshot,
            expectedScope: fixture.deviceScope
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let enabledGate = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try .init(identifier: "SET-090", value: .boolean(true)),
                try .init(identifier: "SET-095", value: .string("")),
                try .init(identifier: "SET-096", value: .string("2001:db8::9"))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        let projection = try M10DeviceConnectivityConfiguration(
            snapshot: try XCTUnwrap(enabledGate.proposedSnapshot),
            expectedScope: fixture.deviceScope
        )
        XCTAssertNil(projection.tunnelOverridePeerAddress, "SET-095's explicit empty legacy value means automatic routing.")
        XCTAssertEqual(projection.remoteServerAddress?.value, "2001:db8::9")

        let configuredIPv6 = try fixture.snapshot(revision: 4, values: [
            "SET-090": SettingValue(boolean: true),
            "SET-096": SettingValue(string: "2001:db8::9")
        ])
        let disablingGate = try fixture.schema.validate(
            fixture.candidate(against: configuredIPv6, entries: [
                try .init(identifier: "SET-090", value: .boolean(false))
            ]),
            against: configuredIPv6,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(disablingGate.isValid, "The gate cannot be disabled while a persisted IPv6 endpoint remains configured.")
        XCTAssertNil(disablingGate.proposedSnapshot)
        XCTAssertTrue(disablingGate.normalizedChanges.isEmpty)

        let clearingEndpoint = try fixture.schema.validate(
            fixture.candidate(against: configuredIPv6, entries: [
                try .init(identifier: "SET-090", value: .boolean(false)),
                try .init(identifier: "SET-096", action: .reset)
            ]),
            against: configuredIPv6,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(clearingEndpoint.isValid, "A disabled gate is valid once all IPv6 endpoint values are removed.")
    }

    func testAliasMigrationIsBoundedTypedAndDoesNotCopyUnknownValues() throws {
        let fixture = try M10SettingsFixture()
        let migration = try M10Settings.migrateConfiguration([
            .init(key: "enableEMPforWireguard", value: SettingValue(boolean: true)),
            .init(key: "remotePairingPortOverride", value: SettingValue(string: "")),
            .init(key: "TunnelOverridePeerIp", value: SettingValue(string: "")),
            .init(key: "futurePrivateValue", value: SettingValue(string: "sensitive-value"))
        ], sourceSchema: .unversionedUserDefaults, deviceScope: fixture.deviceScope)

        XCTAssertEqual(migration.schemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(migration.settings.map { $0.identity.id.rawValue }, ["SET-024", "SET-026", "SET-095"])
        XCTAssertTrue(migration.settings.allSatisfy { $0.identity.scope == fixture.deviceScope })
        XCTAssertTrue(migration.settings.allSatisfy { $0.businessOwner == .deviceConnectivity })
        XCTAssertEqual(migration.settings.first { $0.identity.id.rawValue == "SET-026" }?.value.integerValue, 0)
        XCTAssertEqual(migration.settings.first { $0.identity.id.rawValue == "SET-095" }?.value.stringValue, "")
        XCTAssertEqual(migration.unconsumedLegacyKeys, ["futurePrivateValue"])
        XCTAssertFalse(String(describing: migration).contains("sensitive-value"))
        XCTAssertFalse(String(reflecting: migration).contains("sensitive-value"))

        XCTAssertThrowsError(try M10Settings.migrateConfiguration([
            .init(key: "enableEMPforWireguard", value: SettingValue(boolean: true)),
            .init(key: "enableEMPforWireguard", value: SettingValue(boolean: false))
        ], sourceSchema: .unversionedUserDefaults, deviceScope: fixture.deviceScope))
        XCTAssertThrowsError(try M10Settings.migrateConfiguration([
            .init(key: "enableEMPforWireguard", value: SettingValue(string: "true"))
        ], sourceSchema: .unversionedUserDefaults, deviceScope: fixture.deviceScope))
        XCTAssertThrowsError(try M10Settings.migrateConfiguration(
            [], sourceSchema: .version(2), deviceScope: fixture.deviceScope
        ))
        XCTAssertThrowsError(try M10Settings.migrateConfiguration(
            [], sourceSchema: .unversionedUserDefaults, deviceScope: fixture.globalScope
        ))
    }

    func testOwnerStateMigrationKeepsInternalValuesOutOfM02AndFailsClosed() throws {
        let migration = try M10Settings.migrateOwnerState([
            .init(key: "lastDiscoveredRemotePairingPort", value: SettingValue(integer: 0)),
            .init(key: "activePairingProtocol", value: SettingValue(string: "unknown")),
            .init(key: "isPairingReset", value: SettingValue(boolean: false)),
            .init(key: "futureOwnerKey", value: SettingValue(string: "private"))
        ], sourceSchema: .unversionedUserDefaults)
        XCTAssertNil(migration.state.lastDiscoveredRemotePairingPort)
        XCTAssertEqual(migration.state.activePairingProtocol, .unknown)
        XCTAssertNil(migration.state.activePairingProtocol?.deviceProtocol)
        XCTAssertFalse(migration.state.isPairingReset)
        XCTAssertEqual(migration.unconsumedLegacyKeys, ["futureOwnerKey"])

        let invalidRawProtocol = try M10Settings.migrateOwnerState([
            .init(key: "activePairingProtocol", value: SettingValue(string: "unsupported"))
        ], sourceSchema: .version(1))
        XCTAssertNil(invalidRawProtocol.state.activePairingProtocol)

        XCTAssertThrowsError(try M10Settings.migrateOwnerState([
            .init(key: "lastDiscoveredRemotePairingPort", value: SettingValue(integer: 65_536))
        ], sourceSchema: .version(1)))
        XCTAssertThrowsError(try M10Settings.migrateOwnerState([
            .init(key: "isPairingReset", value: SettingValue(string: "false"))
        ], sourceSchema: .version(1)))
        XCTAssertThrowsError(try M10Settings.migrateOwnerState(
            [], sourceSchema: .version(2)
        ))
    }

    func testStaleScopeRevisionGenerationCancellationAndDeadlineAreTyped() async throws {
        let fixture = try M10SettingsFixture()
        let current = try fixture.snapshot(revision: 14)
        let candidate = try fixture.candidate(against: current, entries: [])
        XCTAssertThrowsError(try fixture.schema.validate(
            candidate,
            against: current,
            expectedRevision: 13,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.schema.validate(
            candidate,
            against: current,
            currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 9)),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try M10DeviceConnectivityConfiguration(
            snapshot: current,
            expectedScope: fixture.deviceScope,
            expectedRevision: ConfigurationRevision(rawValue: 13)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.schema.validate(
            fixture.candidate(against: current, entries: [], deadline: fixture.now.addingTimeInterval(-1)),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let gate = ValidationGate()
        let task = Task {
            await gate.wait()
            return try fixture.schema.validate(
                candidate,
                against: current,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.open()
        do {
            _ = try await task.value
            XCTFail("Cancelled validation must not produce an accepted snapshot.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testInvalidCandidateLeavesLastGoodSnapshotAndDiffsNeverExposeSensitiveValues() throws {
        let fixture = try M10SettingsFixture()
        let lastGoodAddress = "192.0.2.81"
        let secretLikeDigest = String(repeating: "b", count: 64)
        let current = try fixture.snapshot(revision: 7, values: [
            "SET-096": SettingValue(string: lastGoodAddress),
            "SET-058": SettingValue(stringMap: SettingStringMap(entries: [
                SettingMapEntry(key: secretLikeDigest, value: "true")
            ]))
        ])
        let invalid = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try .init(identifier: "SET-096", value: .string("not-an-address")),
                try .init(identifier: "SET-032", value: .integer(11_000))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(invalid.isValid)
        XCTAssertNil(invalid.proposedSnapshot)
        XCTAssertEqual(current.revision.rawValue, 7)
        XCTAssertEqual(current.setting(try SettingID("SET-096"))?.value.stringValue, lastGoodAddress)
        XCTAssertEqual(current.setting(try SettingID("SET-058"))?.value.stringMapValue?.entries.first?.key, secretLikeDigest)

        let accepted = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try .init(identifier: "SET-096", value: .string("192.0.2.82"))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(accepted.isValid)
        XCTAssertTrue(accepted.diff.entries.contains { $0.settingID.rawValue == "SET-096" })
        let address = try XCTUnwrap(M10IPAddress("192.0.2.82"))
        let diagnostics = [
            String(describing: address), String(reflecting: address),
            String(describing: try XCTUnwrap(accepted.proposedSnapshot)),
            String(reflecting: accepted.diff), String(describing: accepted.diff)
        ]
        XCTAssertTrue(diagnostics.allSatisfy { !$0.contains("192.0.2.82") })
        XCTAssertTrue(diagnostics.allSatisfy { !$0.contains(secretLikeDigest) })
    }

    func testSuppressionMapBoundAllows4096EntriesAndRejectsDuplicatesAfterNormalization() throws {
        let entries = try (0..<4_096).map { index in
            try SettingMapEntry(key: String(format: "%064x", index), value: "true")
        }
        let map = try SettingStringMap(entries: entries)
        let descriptor = try XCTUnwrap(try M10Settings.configurationDescriptors().first {
            $0.id.rawValue == "SET-058"
        })
        XCTAssertEqual(try descriptor.normalizedValue(SettingValue(stringMap: map)).stringMapValue?.entries.count, 4_096)

        XCTAssertThrowsError(try SettingStringMap(entries: [
            SettingMapEntry(key: String(repeating: "A", count: 64), value: "true"),
            SettingMapEntry(key: String(repeating: "a", count: 64), value: "false")
        ]))
        XCTAssertThrowsError(try SettingStringMap(entries: (0...4_096).map { index in
            try SettingMapEntry(key: String(format: "%064x", index), value: "true")
        }))
    }

    func testSessionSelectionMustComeFromBoundedActiveInterfacesAndDescriptionsRedactIDs() throws {
        let selected = try M10ServerInterfaceID("en0-secret-interface")
        let valid = try M10WirelessPairingSessionOptions(
            dialogMode: .client,
            selectedServerInterfaceID: selected,
            selectedEndpointOption: .discovered,
            activeServerInterfaceIDs: [selected]
        )
        XCTAssertEqual(valid.selectedServerInterfaceID, selected)
        XCTAssertThrowsError(try M10WirelessPairingSessionOptions(
            selectedServerInterfaceID: selected,
            activeServerInterfaceIDs: []
        ))
        XCTAssertThrowsError(try M10ServerInterfaceID(String(repeating: "x", count: 129)))
        XCTAssertFalse(String(describing: valid).contains(selected.value))
        XCTAssertFalse(String(reflecting: valid).contains(selected.value))
    }

    func testPublicValuesRemainSendableAndOwnerStateCannotEnterM02Registry() throws {
        func requireSendable<T: Sendable>(_: T.Type) {}
        requireSendable(M10IPAddress.self)
        requireSendable(M10GatewayBackendPreference.self)
        requireSendable(M10PairingProtocolValue.self)
        requireSendable(M10PairingFileEditSuppressions.self)
        requireSendable(M10DeviceConnectivityConfiguration.self)
        requireSendable(M10DeviceConnectivityOwnerState.self)
        requireSendable(M10ConfigurationMigration.self)
        requireSendable(M10OwnerStateMigration.self)
        requireSendable(M10WirelessPairingSessionOptions.self)
        requireSendable(SettingDescriptorRegistry.self)

        let fixture = try M10SettingsFixture()
        let schema = try M10Settings.configurationSchema()
        let current = try fixture.snapshot(revision: 1)
        let internalCandidate = try fixture.candidate(against: current, entries: [
            try .init(identifier: "SET-027", value: .integer(1234))
        ])
        let result = try schema.validate(
            internalCandidate,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(result.isValid)
        XCTAssertTrue(try M10Settings.ownerStateDescriptors().allSatisfy {
            $0.writer == .deviceConnectivity && $0.businessOwner == .deviceConnectivity
        })
    }
}

private struct M10SettingsFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let installationID = InstallationID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000011")!)
    let deviceScope: SettingScope
    let globalScope: SettingScope
    let generations: ContextGenerations
    let schema: SettingSchema

    init() throws {
        deviceScope = try SettingScope(
            installationID: installationID,
            deviceID: DeviceID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000012")!)
        )
        globalScope = try SettingScope(installationID: installationID)
        generations = ContextGenerations(device: DeviceGeneration(rawValue: 2))
        schema = try M10Settings.configurationSchema()
    }

    func snapshot(revision: UInt64, values: [String: SettingValue] = [:], scope: SettingScope? = nil) throws -> ConfigSnapshot {
        let selectedScope = scope ?? deviceScope
        let settings = try values.keys.sorted().map { rawID in
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID(rawID), scope: selectedScope),
                value: values[rawID]!,
                businessOwner: .deviceConnectivity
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

    func candidate(
        against snapshot: ConfigSnapshot,
        entries: [SettingCandidateEntry],
        deadline: Date? = nil
    ) throws -> ConfigurationCandidate {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000099")!),
            scope: snapshot.scope.identity,
            configurationRevision: snapshot.revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
        return try ConfigurationCandidate(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: context,
            entries: entries
        )
    }
}

private actor ValidationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var hasEntered = false

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            hasEntered = true
            enteredContinuation?.resume()
            enteredContinuation = nil
        }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}
