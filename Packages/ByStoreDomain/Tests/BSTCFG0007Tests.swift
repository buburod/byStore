import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0007Tests: XCTestCase {
    func testRegistryMatchesBothAccountScopedM13CrosswalkLeaves() throws {
        let descriptors = try M13Settings.configurationDescriptors()
        let registry = try M13Settings.configurationRegistry()
        XCTAssertEqual(registry.descriptors, descriptors.sorted { $0.id.rawValue < $1.id.rawValue })
        XCTAssertEqual(Set(descriptors.map { $0.id.rawValue }), ["SET-005", "SET-006"])

        let enabled = try XCTUnwrap(registry.descriptor(for: try SettingID("SET-005")))
        XCTAssertEqual(enabled.aliases, ["isSideJITServerEnabled"])
        XCTAssertEqual(enabled.valueKind, .boolean)
        XCTAssertEqual(enabled.upstreamDefault, .value(SettingValue(boolean: false)))
        XCTAssertEqual(enabled.acceptedOverride, .absent)
        XCTAssertEqual(enabled.defaultOrigin, .upstream)
        XCTAssertEqual(enabled.definition.allowedValues, [SettingValue(boolean: false), SettingValue(boolean: true)])
        XCTAssertEqual(enabled.businessOwner, .jit)
        XCTAssertEqual(enabled.writer, .configuration)
        XCTAssertEqual(enabled.scopes, [.account])
        XCTAssertEqual(enabled.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(enabled.definition.effect, .invalidateGeneration)
        XCTAssertEqual(enabled.definition.transition, .drain)
        XCTAssertTrue(enabled.definition.requiresExplicitAuthorization)
        XCTAssertFalse(enabled.isSensitive)

        let address = try XCTUnwrap(registry.descriptor(for: try SettingID("SET-006")))
        XCTAssertEqual(address.aliases, ["textInputSideJITServerurl"])
        XCTAssertEqual(address.valueKind, .string)
        XCTAssertEqual(address.upstreamDefault, .absent)
        XCTAssertEqual(address.acceptedOverride, .absent)
        XCTAssertNil(address.defaultOrigin)
        XCTAssertEqual(address.businessOwner, .jit)
        XCTAssertEqual(address.writer, .configuration)
        XCTAssertEqual(address.scopes, [.account])
        XCTAssertEqual(address.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(address.definition.effect, .invalidateGeneration)
        XCTAssertEqual(address.definition.transition, .drain)
        XCTAssertTrue(address.definition.requiresExplicitAuthorization)
        XCTAssertTrue(address.isSensitive)
        XCTAssertEqual(address.valueConstraint, .developerToolsServerAddress)
    }

    func testM13SchemaComposesWithExistingOwnerRegistriesWithoutTakingM04Settings() throws {
        let m01 = try M01Settings.configurationDescriptors()
        let m03 = try M03Settings.configurationDescriptors()
        let m04 = try ProviderSettings.configurationDescriptors()
        let m13 = try M13Settings.configurationDescriptors()
        let all = try SettingDescriptorRegistry(descriptors: m01 + m03 + m04 + m13)
        XCTAssertEqual(all.descriptors.count,
                       m01.count + m03.count + m04.count + m13.count)
        XCTAssertEqual(M13Settings.configurationSchemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(all.descriptor(for: try SettingID("SET-005"))?.businessOwner, .jit)
        XCTAssertEqual(all.descriptor(for: try SettingID("SET-006"))?.businessOwner, .jit)
        XCTAssertFalse(try M13Settings.configurationDescriptors().contains { $0.businessOwner == .anisette })
    }

    func testAbsentValuesResolveToUpstreamDefaultsInFrozenAccountProjection() throws {
        let fixture = try SettingsFixture()
        let snapshot = try fixture.snapshot(revision: 12)
        let configuration = try M13DeveloperToolsConfiguration(snapshot: snapshot, expectedScope: fixture.scope)

        XCTAssertEqual(configuration.scope, fixture.scope)
        XCTAssertEqual(configuration.revision.rawValue, 12)
        XCTAssertFalse(configuration.serverPathPreferred)
        XCTAssertNil(configuration.serverAddress)
        XCTAssertFalse(String(describing: configuration).contains("isSideJITServerEnabled"))
    }

    func testLegacyAliasesNormalizeToCanonicalRowsAndSurviveSnapshotReconstruction() throws {
        let fixture = try SettingsFixture()
        let current = try fixture.snapshot(revision: 3)
        let result = try fixture.schema.validate(
            fixture.candidate(
                against: current,
                entries: [
                    try SettingCandidateEntry(identifier: "isSideJITServerEnabled", value: .boolean(true)),
                    try SettingCandidateEntry(identifier: "textInputSideJITServerurl", value: .string("  https://jit.example:8443  "))
                ]
            ),
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(Set(result.proposedSnapshot?.settings.map { $0.identity.id.rawValue } ?? []), ["SET-005", "SET-006"])
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-005"))?.value.booleanValue, true)
        XCTAssertEqual(result.proposedSnapshot?.setting(try SettingID("SET-006"))?.value.stringValue, "https://jit.example:8443")
        XCTAssertTrue(result.normalizedChanges.allSatisfy { $0.identity.scope == fixture.scope })

        // The next owner read uses only the committed canonical snapshot representation.
        let restored = try XCTUnwrap(result.proposedSnapshot)
        let configuration = try M13DeveloperToolsConfiguration(snapshot: restored, expectedScope: fixture.scope)
        XCTAssertEqual(configuration.revision, restored.revision)
        XCTAssertTrue(configuration.serverPathPreferred)
        XCTAssertEqual(configuration.serverAddress?.value, "https://jit.example:8443")
    }

    func testInvalidLegacyAliasValuesRejectTheWholeCandidate() throws {
        let fixture = try SettingsFixture()
        let previousAddress = "https://previous-jit.example"
        let current = try fixture.snapshot(revision: 17, values: [
            "SET-005": SettingValue(boolean: false),
            "SET-006": SettingValue(string: previousAddress)
        ])
        let candidate = try fixture.candidate(against: current, entries: [
            try SettingCandidateEntry(identifier: "isSideJITServerEnabled", value: .string("true")),
            try SettingCandidateEntry(identifier: "textInputSideJITServerurl", value: .string("   "))
        ])

        let result = try fixture.schema.validate(
            candidate,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertFalse(result.isValid)
        XCTAssertNil(result.proposedSnapshot, "A valid alias must not be partially accepted with an invalid alias.")
        XCTAssertTrue(result.issues.contains { $0.settingID?.rawValue == "SET-005" && $0.code == .wrongValueType })
        XCTAssertTrue(result.issues.contains { $0.settingID?.rawValue == "SET-006" && $0.code == .valueNotAllowed })
        XCTAssertEqual(current.revision.rawValue, 17)
        XCTAssertEqual(current.setting(try SettingID("SET-005"))?.value, SettingValue(boolean: false))
        XCTAssertEqual(current.setting(try SettingID("SET-006"))?.value, try SettingValue(string: previousAddress))
    }

    func testConfigurationEffectIsAccountScopedDrainAndGenerationInvalidationWithoutRestart() throws {
        let fixture = try SettingsFixture()
        let descriptor = try XCTUnwrap(M13Settings.configurationDescriptors().first { $0.id.rawValue == "SET-005" })
        let current = try fixture.snapshot(revision: 8)
        let identity = SettingIdentity(id: descriptor.id, scope: fixture.scope)
        let draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: current.id,
            context: fixture.context(revision: current.revision),
            changes: [.set(SettingValue(boolean: true), for: identity)]
        )
        let validation = try draft.validate(
            against: current,
            definitions: [descriptor.id: descriptor.definition],
            expectedRevision: current.revision.rawValue,
            currentGenerations: fixture.generations,
            at: fixture.now
        )

        XCTAssertEqual(validation.affectedOwners, [.jit])
        XCTAssertEqual(validation.effects, [.invalidateGeneration])
        XCTAssertEqual(validation.transitions, [.drain])
        XCTAssertTrue(validation.requiresExplicitAuthorization)
        XCTAssertFalse(validation.transitions.contains(.restart))
    }

    func testInvalidTypeEmptyAddressAndOversizedAddressAreRejectedAtomically() throws {
        let fixture = try SettingsFixture()
        let current = try fixture.snapshot(revision: 21)
        let invalidType = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try SettingCandidateEntry(identifier: "SET-005", value: .string("true"))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(invalidType.isValid)
        XCTAssertNil(invalidType.proposedSnapshot)
        XCTAssertEqual(invalidType.issues.map(\.code), [.wrongValueType])

        let emptyAddress = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try SettingCandidateEntry(identifier: "SET-005", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "SET-006", value: .string("   "))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertFalse(emptyAddress.isValid)
        XCTAssertNil(emptyAddress.proposedSnapshot)
        XCTAssertTrue(emptyAddress.issues.contains { $0.settingID?.rawValue == "SET-006" && $0.code == .valueNotAllowed })
        XCTAssertTrue(current.settings.isEmpty)
        XCTAssertEqual(current.revision.rawValue, 21)

        XCTAssertThrowsError(try SettingValue(string: String(repeating: "a", count: SettingValue.maximumStringBytes + 1)))
        XCTAssertThrowsError(try M13JITServerAddress(" \n "))
        XCTAssertThrowsError(try M13JITServerAddress(String(repeating: "a", count: SettingValue.maximumStringBytes + 1)))
    }

    func testUnknownDuplicateAliasAndWrongScopeCandidatesFailClosed() throws {
        let fixture = try SettingsFixture()
        let current = try fixture.snapshot(revision: 4)

        let unknown = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try SettingCandidateEntry(identifier: "SET-999", value: .boolean(true))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertEqual(unknown.issues.map(\.code), [.unknownIdentifier])
        XCTAssertNil(unknown.proposedSnapshot)

        let duplicate = try fixture.schema.validate(
            fixture.candidate(against: current, entries: [
                try SettingCandidateEntry(identifier: "SET-005", value: .boolean(true)),
                try SettingCandidateEntry(identifier: "isSideJITServerEnabled", value: .boolean(false))
            ]),
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertEqual(duplicate.issues.map(\.code), [.aliasConflict])
        XCTAssertNil(duplicate.proposedSnapshot)

        let global = try SettingScope(installationID: fixture.scope.identity.installationID)
        let globalCurrent = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: global.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 5)),
            scope: global,
            settings: []
        )
        let globalContext = try FrozenContext(
            operationID: OperationID(rawValue: SettingsFixture.uuid(6)),
            scope: global.identity,
            configurationRevision: globalCurrent.revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: fixture.now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
        let globalCandidate = try ConfigurationCandidate(
            scope: global,
            baseSnapshotID: globalCurrent.id,
            context: globalContext,
            entries: [try SettingCandidateEntry(identifier: "SET-005", value: .boolean(true))]
        )
        let wrongScope = try fixture.schema.validate(
            globalCandidate,
            against: globalCurrent,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        XCTAssertFalse(wrongScope.isValid)
        XCTAssertTrue(wrongScope.issues.contains { $0.code == .wrongScope })
        XCTAssertNil(wrongScope.proposedSnapshot)
        XCTAssertThrowsError(try M13DeveloperToolsConfiguration(snapshot: globalCurrent, expectedScope: global)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testCrossAccountProjectionAndCorruptStoredOwnerOrTypeAreRejected() throws {
        let fixture = try SettingsFixture()
        let otherScope = try SettingsFixture(account: 3).scope
        let snapshot = try fixture.snapshot(revision: 6, values: [
            "SET-005": SettingValue(boolean: true),
            "SET-006": try SettingValue(string: "https://jit.example")
        ])
        XCTAssertThrowsError(try M13DeveloperToolsConfiguration(snapshot: snapshot, expectedScope: otherScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongOwner = try fixture.snapshot(
            revision: 6,
            values: ["SET-005": SettingValue(boolean: true)],
            owner: .anisette
        )
        XCTAssertThrowsError(try M13DeveloperToolsConfiguration(snapshot: wrongOwner, expectedScope: fixture.scope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongType = try fixture.snapshot(
            revision: 6,
            values: ["SET-005": SettingValue(string: "true")]
        )
        XCTAssertThrowsError(try M13DeveloperToolsConfiguration(snapshot: wrongType, expectedScope: fixture.scope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testStaleRevisionAndGenerationsReturnTypedStaleFailure() throws {
        let fixture = try SettingsFixture()
        let current = try fixture.snapshot(revision: 9)
        let staleBase = try fixture.snapshot(revision: 8)
        let staleRevisionCandidate = try fixture.candidate(against: staleBase, entries: [
            try SettingCandidateEntry(identifier: "SET-005", value: .boolean(true))
        ])
        XCTAssertThrowsError(try fixture.schema.validate(
            staleRevisionCandidate,
            against: current,
            expectedRevision: 8,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let candidate = try fixture.candidate(against: current, entries: [
            try SettingCandidateEntry(identifier: "SET-005", value: .boolean(true))
        ])
        XCTAssertThrowsError(try fixture.schema.validate(
            candidate,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(account: AccountGeneration(rawValue: 5)),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testExpiredAndCancelledCandidatesDoNotCreateProposedSnapshots() async throws {
        let fixture = try SettingsFixture()
        let current = try fixture.snapshot(revision: 7)
        let expired = try fixture.candidate(
            against: current,
            entries: [try SettingCandidateEntry(identifier: "SET-005", value: .boolean(true))],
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
        let generations = fixture.generations
        let now = fixture.now
        let cancelledCandidate = try fixture.candidate(against: current, entries: [])
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try schema.validate(
                cancelledCandidate,
                against: current,
                currentGenerations: generations,
                at: now
            )
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled candidate unexpectedly validated")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testRedactionCoversEndpointValueDiffSnapshotProjectionAndFailures() throws {
        let fixture = try SettingsFixture()
        let current = try fixture.snapshot(revision: 2)
        let secret = "https://jit.example/path?token=synthetic-private-value"
        let candidate = try fixture.candidate(against: current, entries: [
            try SettingCandidateEntry(identifier: "SET-006", value: .string(secret))
        ])
        let result = try fixture.schema.validate(
            candidate,
            against: current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )
        XCTAssertTrue(result.isValid)

        do {
            _ = try fixture.schema.validate(
                candidate,
                against: current,
                currentGenerations: ContextGenerations(account: AccountGeneration(rawValue: 5)),
                at: fixture.now
            )
            XCTFail("Stale context must reject the sensitive candidate.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertFalse(String(describing: failure).contains(secret))
            XCTAssertFalse(String(reflecting: failure).contains(secret))
        }

        let address = try XCTUnwrap(result.proposedSnapshot?.setting(try SettingID("SET-006"))?.value.stringValue)
        let projection = try M13DeveloperToolsConfiguration(
            snapshot: XCTUnwrap(result.proposedSnapshot),
            expectedScope: fixture.scope
        )
        for diagnostic in [
            String(describing: try M13JITServerAddress(address)),
            String(reflecting: try M13JITServerAddress(address)),
            String(describing: projection),
            String(reflecting: projection),
            String(describing: result.diff),
            String(reflecting: result.proposedSnapshot as Any),
            String(describing: result),
            String(describing: candidate)
        ] {
            XCTAssertFalse(diagnostic.contains("synthetic-private-value"))
        }
    }

    func testSendableAndExternalConsumerCanReadOnlyUseTheTypedProjection() throws {
        requireSendable(M13JITServerAddress.self)
        requireSendable(M13DeveloperToolsConfiguration.self)
        requireSendable(SettingDescriptorRegistry.self)
        requireSendable(SettingSchema.self)

        let fixture = try SettingsFixture()
        let snapshot = try fixture.snapshot(revision: 1, values: [
            "SET-005": SettingValue(boolean: false),
            "SET-006": SettingValue(string: "https://jit.example")
        ])
        let projection = try ExternalM13Consumer().read(snapshot: snapshot, scope: fixture.scope)
        XCTAssertFalse(projection.serverPathPreferred)
        XCTAssertEqual(projection.serverAddress?.value, "https://jit.example")
        XCTAssertEqual(projection.scope, fixture.scope)
    }
}

private struct SettingsFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let scope: SettingScope
    let generations: ContextGenerations
    let schema: SettingSchema

    init(account: UInt8 = 2) throws {
        scope = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            accountID: AccountID(rawValue: Self.uuid(account))
        )
        generations = ContextGenerations(account: AccountGeneration(rawValue: 4))
        schema = try M13Settings.configurationSchema()
    }

    func snapshot(revision: UInt64, values: [String: SettingValue] = [:], owner: ConfigurationModule = .jit) throws -> ConfigSnapshot {
        let settings = try values.keys.sorted().map { key -> ConfigurationSetting in
            let id = try SettingID(key)
            let identity = SettingIdentity(id: id, scope: scope)
            return ConfigurationSetting(identity: identity, value: values[key]!, businessOwner: owner)
        }
        return try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: scope,
            settings: settings
        )
    }

    func context(revision: ConfigurationRevision, deadline: Date? = nil) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(5)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
    }

    func candidate(
        scope candidateScope: SettingScope? = nil,
        against snapshot: ConfigSnapshot,
        entries: [SettingCandidateEntry],
        deadline: Date? = nil
    ) throws -> ConfigurationCandidate {
        let targetScope = candidateScope ?? snapshot.scope
        return try ConfigurationCandidate(
            scope: targetScope,
            baseSnapshotID: snapshot.id,
            context: try FrozenContext(
                operationID: OperationID(rawValue: Self.uuid(5)),
                scope: targetScope.identity,
                configurationRevision: snapshot.revision,
                generations: generations,
                deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(300)),
                interactionPolicy: .foreground
            ),
            entries: entries
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private struct ExternalM13Consumer {
    func read(snapshot: ConfigSnapshot, scope: SettingScope) throws -> M13DeveloperToolsConfiguration {
        try M13DeveloperToolsConfiguration(snapshot: snapshot, expectedScope: scope)
    }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
