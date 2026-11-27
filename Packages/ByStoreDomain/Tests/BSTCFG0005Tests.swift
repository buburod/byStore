import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0005Tests: XCTestCase {
    func testDescriptorsKeepSET065InAccountConfigurationAndSET003InOwnerState() throws {
        let configuration = try M03Settings.configurationDescriptors()
        XCTAssertEqual(
            Set(configuration.map(\.id.rawValue)),
            Set(["SET-065"] + (115...124).map { "SET-\($0)" })
        )

        let keepHeaders = try XCTUnwrap(configuration.first)
        XCTAssertEqual(keepHeaders.aliases, ["keepSideSignHeadersAfterLogout"])
        XCTAssertEqual(keepHeaders.valueKind, .boolean)
        XCTAssertEqual(keepHeaders.upstreamDefault, .value(SettingValue(boolean: true)))
        XCTAssertEqual(keepHeaders.acceptedOverride, .absent)
        XCTAssertEqual(keepHeaders.defaultOrigin, .upstream)
        XCTAssertEqual(keepHeaders.definition.allowedValues, [SettingValue(boolean: false), SettingValue(boolean: true)])
        XCTAssertEqual(keepHeaders.businessOwner, .accounts)
        XCTAssertEqual(keepHeaders.writer, .configuration)
        XCTAssertEqual(keepHeaders.scopes, [.account])
        XCTAssertEqual(keepHeaders.definition.migration, .explicitAliasMapping)
        XCTAssertEqual(keepHeaders.definition.effect, .applyLive)
        XCTAssertEqual(keepHeaders.definition.transition, .none)

        let ownerState = try M03Settings.ownerStateDescriptors()
        XCTAssertEqual(ownerState.map(\.id.rawValue), ["SET-003"])
        let fingerprint = try XCTUnwrap(ownerState.first)
        XCTAssertEqual(fingerprint.aliases, ["acctFileChecksum"])
        XCTAssertEqual(fingerprint.valueKind, .string)
        XCTAssertEqual(fingerprint.upstreamDefault, .absent)
        XCTAssertNil(fingerprint.defaultOrigin)
        XCTAssertEqual(fingerprint.businessOwner, .accounts)
        XCTAssertEqual(fingerprint.writer, .accounts)
        XCTAssertEqual(fingerprint.scopes, [.global])
        XCTAssertEqual(fingerprint.definition.migration, .ownerReconstruction)
        XCTAssertEqual(fingerprint.definition.effect, .none)
        XCTAssertEqual(fingerprint.definition.transition, .none)
        XCTAssertTrue(fingerprint.isSensitive)

        let registry = try M03Settings.configurationRegistry()
        XCTAssertNotNil(registry.descriptor(for: try SettingID("SET-065")))
        XCTAssertNil(registry.descriptor(for: try SettingID("SET-003")))
        let internalChange = SettingChange.set(
            try SettingValue(string: String(repeating: "a", count: 64)),
            for: SettingIdentity(id: fingerprint.id, scope: try globalScope())
        )
        XCTAssertEqual(fingerprint.definition.accepts(internalChange), .wrongWriter)
    }

    func testAbsentSET065ResolvesUpstreamDefaultAndValidChangeBuildsOwnerRequest() throws {
        let fixture = try ConfigurationFixture()
        let defaultResult = try fixture.validate(entries: [])

        XCTAssertTrue(defaultResult.isValid)
        XCTAssertEqual(defaultResult.proposedSnapshot?.setting(try SettingID("SET-065"))?.value.booleanValue, true)
        XCTAssertEqual(defaultResult.proposedSnapshotID?.revision.rawValue, 8)
        XCTAssertEqual(
            defaultResult.diff.entries
                .filter { $0.settingID.rawValue == "SET-065" }
                .map(\.newOrigin),
            [.upstreamDefault]
        )
        XCTAssertEqual(fixture.current.settings, [])
        XCTAssertEqual(fixture.current.revision.rawValue, 7)

        let changed = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "keepSideSignHeadersAfterLogout", value: .boolean(false))
        ])
        XCTAssertTrue(changed.isValid)
        XCTAssertEqual(changed.proposedSnapshot?.setting(try SettingID("SET-065"))?.value.booleanValue, false)
        XCTAssertEqual(changed.normalizedChanges.count, 1)
        XCTAssertEqual(changed.normalizedChanges.first?.identity.scope, fixture.scope)

        let descriptor = try XCTUnwrap(fixture.schema.registry.descriptor(for: try SettingID("SET-065")))
        let request = try ConfigurationOwnerChangeRequest(
            idempotencyKey: Self.uuid(9),
            owner: .accounts,
            scope: fixture.scope,
            baseSnapshotID: fixture.current.id,
            targetSnapshotID: try XCTUnwrap(changed.proposedSnapshotID),
            context: fixture.context,
            changes: changed.normalizedChanges,
            effects: [descriptor.definition.effect],
            transitions: [descriptor.definition.transition]
        )
        XCTAssertEqual(request.owner, .accounts)
        XCTAssertEqual(request.scope, fixture.scope)
        XCTAssertEqual(request.changes, changed.normalizedChanges)
        XCTAssertEqual(request.effects, [.applyLive])
        XCTAssertEqual(request.transitions, [.none])
        XCTAssertEqual(request.targetSnapshotID.revision.rawValue, 8)
        // This proves the owner-bound contract data only; it does not execute a production owner effect.
    }

    func testWrongScopeTypeAndUnknownOwnerMetadataRejectTheWholeCandidate() throws {
        let accountFixture = try ConfigurationFixture()
        let wrongType = try accountFixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-065", value: .string("false"))
        ])
        XCTAssertFalse(wrongType.isValid)
        XCTAssertNil(wrongType.proposedSnapshot)
        XCTAssertTrue(wrongType.issues.contains { $0.code == .wrongValueType })

        let globalFixture = try ConfigurationFixture(global: true)
        let wrongScope = try globalFixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-065", value: .boolean(false))
        ])
        XCTAssertFalse(wrongScope.isValid)
        XCTAssertNil(wrongScope.proposedSnapshot)
        XCTAssertTrue(wrongScope.issues.contains { $0.code == .wrongScope })

        let internalSetting = try accountFixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-003", value: .string(String(repeating: "a", count: 64)))
        ])
        XCTAssertFalse(internalSetting.isValid)
        XCTAssertNil(internalSetting.proposedSnapshot)
        XCTAssertTrue(internalSetting.issues.contains { $0.code == .unknownIdentifier })
        XCTAssertEqual(accountFixture.current.settings, [])
    }

    func testDuplicateCanonicalAndAliasEntriesRejectWithoutPartialAcceptance() throws {
        let fixture = try ConfigurationFixture()
        let candidates: [[SettingCandidateEntry]] = [
            [
                try SettingCandidateEntry(identifier: "SET-065", value: .boolean(false)),
                try SettingCandidateEntry(identifier: "SET-065", value: .boolean(true))
            ],
            [
                try SettingCandidateEntry(identifier: "SET-065", value: .boolean(false)),
                try SettingCandidateEntry(identifier: "keepSideSignHeadersAfterLogout", value: .boolean(true))
            ]
        ]

        for entries in candidates {
            let result = try fixture.validate(entries: entries)
            XCTAssertFalse(result.isValid)
            XCTAssertNil(result.proposedSnapshot)
            XCTAssertNil(result.proposedSnapshotID)
            XCTAssertTrue(result.normalizedChanges.isEmpty)
        }

        let combinedFailure = try fixture.validate(entries: [
            SettingCandidateEntry(identifier: "SET-065", value: .boolean(false)),
            SettingCandidateEntry(identifier: "unknown-setting", value: .boolean(true))
        ])
        XCTAssertFalse(combinedFailure.isValid)
        XCTAssertNil(combinedFailure.proposedSnapshot)
        XCTAssertTrue(combinedFailure.normalizedChanges.isEmpty)
        XCTAssertEqual(fixture.current.settings, [])
        XCTAssertEqual(fixture.current.revision.rawValue, 7)
    }

    func testStaleRevisionAndIndependentAccountGenerationFailClosed() throws {
        let fixture = try ConfigurationFixture()
        let candidate = try fixture.candidate(entries: [
            SettingCandidateEntry(identifier: "SET-065", value: .boolean(false))
        ])
        XCTAssertThrowsError(try fixture.schema.validate(
            candidate,
            against: fixture.current,
            expectedRevision: 6,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try fixture.schema.validate(
            candidate,
            against: fixture.current,
            expectedRevision: 7,
            currentGenerations: ContextGenerations(account: AccountGeneration(rawValue: 12)),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertEqual(fixture.current.settings, [])
        XCTAssertEqual(fixture.current.revision.rawValue, 7)
    }

    func testExpiredAndCancelledCandidatesDoNotChangeLastGoodSnapshot() async throws {
        let fixture = try ConfigurationFixture()
        let candidate = try fixture.candidate(entries: [
            SettingCandidateEntry(identifier: "SET-065", value: .boolean(false))
        ])
        let expiredCandidate = try fixture.candidate(
            entries: candidate.entries,
            deadline: fixture.now
        )
        XCTAssertThrowsError(try fixture.schema.validate(
            expiredCandidate,
            against: fixture.current,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let task = Task {
            // Cancel synchronously inside the task before calling the validator. This tests
            // Task.isCancelled without relying on task scheduling or a cancellation race.
            withUnsafeCurrentTask { currentTask in
                currentTask?.cancel()
            }
            _ = try fixture.schema.validate(
                candidate,
                against: fixture.current,
                currentGenerations: fixture.generations,
                at: fixture.now
            )
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancelled validation")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }

        XCTAssertEqual(fixture.current.settings, [])
        XCTAssertEqual(fixture.current.revision.rawValue, 7)
    }

    func testFingerprintIsValidatedCanonicalAndDeterministicallyReconstructed() throws {
        let lowercase = String(repeating: "ab12", count: 16)
        let uppercase = lowercase.uppercased()
        XCTAssertEqual(try M03AccountFileFingerprint(lowercase), try M03AccountFileFingerprint(uppercase))
        XCTAssertEqual(try M03AccountFileFingerprint(uppercase).value, lowercase)
        XCTAssertNil(try M03Settings.migrateAccountImportState([], sourceSchema: .version(1)).state.fileFingerprint)
        XCTAssertNil(try M03Settings.migrateAccountImportState([], sourceSchema: .unversionedUserDefaults).state.fileFingerprint)

        let entries = [
            try M03LegacySettingEntry(key: "unrelatedMetadata", value: SettingValue(string: "do-not-copy-this-value")),
            try M03LegacySettingEntry(key: "acctFileChecksum", value: SettingValue(string: uppercase))
        ]
        let first = try M03Settings.migrateAccountImportState(entries, sourceSchema: .unversionedUserDefaults)
        let restarted = try M03Settings.migrateAccountImportState(entries, sourceSchema: .unversionedUserDefaults)
        XCTAssertEqual(first, restarted)
        XCTAssertEqual(first.schemaVersion, 1)
        XCTAssertEqual(first.state.fileFingerprint?.value, lowercase)
        XCTAssertEqual(first.unconsumedLegacyKeys, ["unrelatedMetadata"])
        XCTAssertFalse(first.unconsumedLegacyKeys.contains("do-not-copy-this-value"))

        let versioned = try M03Settings.migrateAccountImportState(entries, sourceSchema: .version(1))
        XCTAssertEqual(versioned, first)
    }

    func testFingerprintMigrationRejectsWrongTypesMalformedDuplicatesAndUnknownVersions() throws {
        XCTAssertThrowsError(try M03AccountFileFingerprint(String(repeating: "a", count: 63)))
        XCTAssertThrowsError(try M03AccountFileFingerprint(String(repeating: "g", count: 64)))
        XCTAssertThrowsError(try M03AccountFileFingerprint(String(repeating: "é", count: 32)))

        let wrongType = [try M03LegacySettingEntry(key: "acctFileChecksum", value: SettingValue(boolean: true))]
        XCTAssertThrowsError(try M03Settings.migrateAccountImportState(wrongType, sourceSchema: .unversionedUserDefaults)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let malformed = [try M03LegacySettingEntry(key: "acctFileChecksum", value: SettingValue(string: "not-a-digest"))]
        XCTAssertThrowsError(try M03Settings.migrateAccountImportState(malformed, sourceSchema: .unversionedUserDefaults)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let duplicate = [
            try M03LegacySettingEntry(key: "acctFileChecksum", value: SettingValue(string: String(repeating: "a", count: 64))),
            try M03LegacySettingEntry(key: "acctFileChecksum", value: SettingValue(string: String(repeating: "b", count: 64)))
        ]
        XCTAssertThrowsError(try M03Settings.migrateAccountImportState(duplicate, sourceSchema: .unversionedUserDefaults)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try M03Settings.migrateAccountImportState([], sourceSchema: .version(2))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let oversized = try (0...ConfigSnapshot.maximumCompatibilityEntries).map {
            try M03LegacySettingEntry(key: "unknown-\($0)", value: SettingValue(boolean: false))
        }
        XCTAssertThrowsError(try M03Settings.migrateAccountImportState(oversized, sourceSchema: .version(1))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testFingerprintMigrationRecognizesOnlyExactLegacyKeyAndPreservesCaseVariants() throws {
        let variants = ["ACCTFILECHECKSUM", "acctfilechecksum", "AcctFileChecksum"]
        for variant in variants {
            let entry = try M03LegacySettingEntry(
                key: variant,
                value: SettingValue(string: String(repeating: "a", count: 64))
            )
            let migration = try M03Settings.migrateAccountImportState(
                [entry],
                sourceSchema: .unversionedUserDefaults
            )
            XCTAssertNil(migration.state.fileFingerprint)
            XCTAssertEqual(migration.unconsumedLegacyKeys, [variant])
        }

        let exact = try M03LegacySettingEntry(
            key: "acctFileChecksum",
            value: SettingValue(string: String(repeating: "b", count: 64))
        )
        let variant = try M03LegacySettingEntry(
            key: "ACCTFILECHECKSUM",
            value: SettingValue(string: String(repeating: "c", count: 64))
        )
        let firstOrder = try M03Settings.migrateAccountImportState(
            [variant, exact],
            sourceSchema: .unversionedUserDefaults
        )
        let secondOrder = try M03Settings.migrateAccountImportState(
            [exact, variant],
            sourceSchema: .unversionedUserDefaults
        )
        XCTAssertEqual(firstOrder, secondOrder)
        XCTAssertEqual(firstOrder.state.fileFingerprint?.value, String(repeating: "b", count: 64))
        XCTAssertEqual(firstOrder.unconsumedLegacyKeys, ["ACCTFILECHECKSUM"])
    }

    func testLegacyInputBoundsAndDiagnosticsRedactFingerprintAndValues() throws {
        XCTAssertThrowsError(try M03LegacySettingEntry(key: "bad\nkey", value: SettingValue(boolean: true)))
        XCTAssertThrowsError(try M03LegacySettingEntry(
            key: String(repeating: "k", count: ConfigurationCompatibilityEntry.maximumKeyBytes + 1),
            value: SettingValue(boolean: true)
        ))

        requireSendable(M03AccountFileFingerprint.self)
        requireSendable(M03LegacySettingEntry.self)
        requireSendable(M03AccountImportState.self)
        requireSendable(M03AccountImportMigration.self)

        let fingerprintString = String(repeating: "cafe", count: 16)
        let fingerprint = try M03AccountFileFingerprint(fingerprintString)
        let entry = try M03LegacySettingEntry(key: "owner-private-metadata", value: SettingValue(string: fingerprintString))
        let state = M03AccountImportState(fileFingerprint: fingerprint)
        let migration = try M03Settings.migrateAccountImportState([entry], sourceSchema: .version(1))
        let diagnosticStrings = [
            String(describing: fingerprint), String(reflecting: fingerprint),
            String(describing: entry), String(reflecting: entry),
            String(describing: state), String(reflecting: state),
            String(describing: migration), String(reflecting: migration)
        ]
        for output in diagnosticStrings {
            XCTAssertFalse(output.contains(fingerprintString))
            XCTAssertFalse(output.contains("owner-private-metadata"))
        }
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}

private struct ConfigurationFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let scope: SettingScope
    let generations: ContextGenerations
    let context: FrozenContext
    let current: ConfigSnapshot
    let schema: SettingSchema

    init(global: Bool = false) throws {
        let installationID = InstallationID(rawValue: Self.uuid(1))
        if global {
            scope = try SettingScope(installationID: installationID)
            generations = ContextGenerations()
        } else {
            scope = try SettingScope(installationID: installationID, accountID: AccountID(rawValue: Self.uuid(2)))
            generations = ContextGenerations(account: AccountGeneration(rawValue: 11))
        }
        let revision = ConfigurationRevision(rawValue: 7)
        current = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1, revision: revision),
            scope: scope,
            settings: []
        )
        context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
        schema = try SettingSchema(registry: M03Settings.configurationRegistry())
    }

    func candidate(entries: [SettingCandidateEntry], deadline: Date? = nil) throws -> ConfigurationCandidate {
        let candidateContext = try FrozenContext(
            operationID: context.operationID,
            scope: scope.identity,
            configurationRevision: current.revision,
            generations: generations,
            deadline: OperationDeadline(instant: deadline ?? now.addingTimeInterval(600)),
            interactionPolicy: .foreground
        )
        return try ConfigurationCandidate(
            scope: scope,
            baseSnapshotID: current.id,
            context: candidateContext,
            entries: entries
        )
    }

    func validate(entries: [SettingCandidateEntry], deadline: Date? = nil) throws -> SettingSchemaValidation {
        try schema.validate(
            candidate(entries: entries, deadline: deadline),
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: generations,
            at: now
        )
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}

private func globalScope() throws -> SettingScope {
    try SettingScope(installationID: InstallationID(rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))))
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
