import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0022Tests: XCTestCase {
    /// Independent oracle transcribed from the SET crosswalk and pinned OperationStep source.
    /// Keep this list literal and independent of the production registry and enum ordering.
    private static let canonicalContracts: [CanonicalLoggingSetting] = [
        .init(id: "SET-139", step: .backupAppData, alias: "Step_backupAppData", migrationValue: true),
        .init(id: "SET-140", step: .cacheApp, alias: "Step_cacheApp", migrationValue: false),
        .init(id: "SET-141", step: .cleanStagedApp, alias: "Step_cleanStagedApp", migrationValue: true),
        .init(id: "SET-142", step: .deactivateApp, alias: "Step_deactivateApp", migrationValue: false),
        .init(id: "SET-143", step: .downloadApp, alias: "Step_downloadApp", migrationValue: true),
        .init(id: "SET-144", step: .exportResignedIPA, alias: "Step_exportResignedIPA", migrationValue: false),
        .init(id: "SET-145", step: .fetchProvisioningProfiles, alias: "Step_fetchProvisioningProfiles", migrationValue: true),
        .init(id: "SET-146", step: .installApp, alias: "Step_installApp", migrationValue: false),
        .init(id: "SET-147", step: .markAppInactive, alias: "Step_markAppInactive", migrationValue: true),
        .init(id: "SET-148", step: .stageBackupApp, alias: "Step_stageBackupApp", migrationValue: false),
        .init(id: "SET-149", step: .changeAppIcon, alias: "Step_changeAppIcon", migrationValue: true),
        .init(id: "SET-150", step: .prepareAppExtensionBundleIDs, alias: "Step_prepareAppExtensionBundleIDs", migrationValue: false),
        .init(id: "SET-151", step: .preflightChecks, alias: "Step_preflightChecks", migrationValue: true),
        .init(id: "SET-152", step: .refreshApp, alias: "Step_refreshApp", migrationValue: false),
        .init(id: "SET-153", step: .removeApp, alias: "Step_removeApp", migrationValue: true),
        .init(id: "SET-154", step: .removeBackupData, alias: "Step_removeBackupData", migrationValue: false),
        .init(id: "SET-155", step: .removeAppExtensions, alias: "Step_removeAppExtensions", migrationValue: true),
        .init(id: "SET-156", step: .resignApp, alias: "Step_resignApp", migrationValue: false),
        .init(id: "SET-157", step: .restoreAppData, alias: "Step_restoreAppData", migrationValue: true),
        .init(id: "SET-158", step: .sendApp, alias: "Step_sendApp", migrationValue: false),
        .init(id: "SET-159", step: .stageApp, alias: "Step_stageApp", migrationValue: true),
        .init(id: "SET-160", step: .uninstallApp, alias: "Step_uninstallApp", migrationValue: false),
        .init(id: "SET-161", step: .userCustomization, alias: "Step_userCustomization", migrationValue: true),
        .init(id: "SET-162", step: .verifyApp, alias: "Step_verifyApp", migrationValue: false),
        .init(id: "SET-163", step: .verifyCertificate, alias: "Step_verifyCertificate", migrationValue: true),
        .init(id: "SET-164", step: .updateAppCertificate, alias: "Step_updateAppCertificate", migrationValue: false),
        .init(id: "SET-165", step: .embedSigningCert, alias: "Step_embedSigningCert", migrationValue: true),
        .init(id: "SET-166", step: .cacheSigningCert, alias: "Step_cacheSigningCert", migrationValue: false),
        .init(id: "SET-167", step: .cacheResignedMetadata, alias: "Step_cacheResignedMetadata", migrationValue: true),
        .init(id: "SET-168", step: .patchInfoPlist, alias: "Step_patchInfoPlist", migrationValue: false),
        .init(id: "SET-169", step: .createIPA, alias: "Step_createIPA", migrationValue: true),
        .init(id: "SET-170", step: .signIn, alias: "Step_signIn", migrationValue: false),
        .init(id: "SET-171", step: .backgroundRefreshApps, alias: "Step_backgroundRefreshApps", migrationValue: true),
        .init(id: "SET-172", step: .clearAppCache, alias: "Step_clearAppCache", migrationValue: false),
        .init(id: "SET-173", step: .enableJIT, alias: "Step_enableJIT", migrationValue: true),
        .init(id: "SET-174", step: .syncAppIDs, alias: "Step_syncAppIDs", migrationValue: false),
        .init(id: "SET-175", step: .fetchSource, alias: "Step_fetchSource", migrationValue: true),
        .init(id: "SET-176", step: .scheduleExpirationWarningNotification, alias: "Step_scheduleExpirationWarningNotification", migrationValue: false),
        .init(id: "SET-177", step: .injectBatchProfiles, alias: "Step_injectBatchProfiles", migrationValue: true),
        .init(id: "SET-178", step: .unknown, alias: "Step_unknown", migrationValue: false)
    ]

    func testAllFortyDescriptorsMatchTheGlobalM02DiagnosticContract() throws {
        let descriptors = try LoggingSettings.configurationDescriptors()
        XCTAssertEqual(descriptors.count, LoggingSettings.settingCount)
        XCTAssertEqual(M18OperationLoggingStep.allCases.count, LoggingSettings.settingCount)

        let productionMappings = LoggingSettings.stepSettingPairs.map { step, number in
            CanonicalLoggingSetting(
                id: "SET-\(number)",
                step: step,
                alias: "Step_\(step.rawValue)",
                migrationValue: false
            )
        }
        let association: (CanonicalLoggingSetting) -> String = {
            "\($0.id)|\($0.step.rawValue)|\($0.alias)"
        }
        XCTAssertEqual(productionMappings.count, 40)
        XCTAssertEqual(Set(productionMappings.map(association)), Set(Self.canonicalContracts.map(association)))
        XCTAssertEqual(Set(productionMappings.map(\.id)).count, 40)
        XCTAssertEqual(Set(productionMappings.map(\.step)).count, 40)
        XCTAssertEqual(Set(productionMappings.map(\.alias)).count, 40)
        XCTAssertEqual(Set(productionMappings.map(\.id)), Set((139...178).map { "SET-\($0)" }))
        XCTAssertEqual(Set(Self.canonicalContracts.map(\.step)), Set(M18OperationLoggingStep.allCases))

        for contract in Self.canonicalContracts {
            let descriptor = try XCTUnwrap(descriptors.first { $0.id.rawValue == contract.id })
            XCTAssertEqual(descriptor.id.rawValue, contract.id)
            XCTAssertEqual(descriptor.aliases, [contract.alias])
            XCTAssertEqual(descriptor.valueKind, .boolean)
            XCTAssertEqual(descriptor.upstreamDefault, .value(SettingValue(boolean: false)))
            XCTAssertEqual(descriptor.acceptedOverride, .absent)
            XCTAssertEqual(descriptor.definition.allowedValues, [
                SettingValue(boolean: false), SettingValue(boolean: true)
            ])
            XCTAssertEqual(descriptor.businessOwner, .diagnostics)
            XCTAssertEqual(descriptor.writer, .configuration)
            XCTAssertEqual(descriptor.scopes, [.global])
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping)
            XCTAssertEqual(descriptor.definition.effect, .applyLive)
            XCTAssertEqual(descriptor.definition.transition, .none)
            XCTAssertTrue(descriptor.definition.requiresExplicitAuthorization)
            XCTAssertFalse(descriptor.isSensitive)
        }
    }

    func testPerOperationPreferenceIsTypedAndGatedByTheMasterSwitch() throws {
        let fixture = try LoggingSettingsFixture()
        let installApp = try fixture.setting("SET-146", true)
        let masterOffSnapshot = try fixture.snapshot(revision: 4, settings: [installApp])
        let masterOff = try M18GlobalConfiguration(
            snapshot: masterOffSnapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: masterOffSnapshot.revision
        )

        XCTAssertTrue(masterOff.operationLogging.enabledSteps.contains(.installApp))
        XCTAssertFalse(masterOff.operationLogging.isOperationLoggingEnabled(for: .installApp))
        XCTAssertFalse(masterOff.operationLogging.isOperationLoggingEnabled(for: .unknown))

        let masterOnSnapshot = try fixture.snapshot(revision: 5, settings: [
            installApp,
            try fixture.setting(M18Settings.verboseOperationsLoggingSettingID, true)
        ])
        let masterOn = try M18GlobalConfiguration(
            snapshot: masterOnSnapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: masterOnSnapshot.revision
        )
        XCTAssertTrue(masterOn.operationLogging.isOperationLoggingEnabled(for: .installApp))
        XCTAssertFalse(masterOn.operationLogging.isOperationLoggingEnabled(for: .unknown))
        XCTAssertFalse(masterOff.operationLogging.masterSwitchEnabled)
        XCTAssertEqual(masterOff.revision, ConfigurationRevision(rawValue: 4))
        XCTAssertEqual(masterOn.revision, ConfigurationRevision(rawValue: 5))
    }

    func testEveryOperationUsesItsExactSettingAcrossTheMasterTruthTable() throws {
        let fixture = try LoggingSettingsFixture()
        var revision: UInt64 = 20

        for contract in Self.canonicalContracts {
            for master in [false, true] {
                for individual: Bool? in [nil, false, true] {
                    var settings = [try fixture.setting(M18Settings.verboseOperationsLoggingSettingID, master)]
                    if let individual {
                        settings.append(try fixture.setting(contract.id, individual))
                    }
                    let snapshot = try fixture.snapshot(revision: revision, settings: settings)
                    let projection = try M18GlobalConfiguration(
                        snapshot: snapshot,
                        expectedScope: fixture.globalScope,
                        expectedRevision: snapshot.revision
                    )
                    let storedValue = individual ?? false
                    XCTAssertEqual(
                        projection.operationLogging.enabledSteps.contains(contract.step),
                        storedValue,
                        "\(contract.id) did not preserve its stored Boolean."
                    )
                    XCTAssertEqual(
                        projection.operationLogging.isOperationLoggingEnabled(for: contract.step),
                        master && storedValue,
                        "\(contract.id) violated the SET-053 truth table."
                    )
                    for other in Self.canonicalContracts where other.step != contract.step {
                        XCTAssertFalse(
                            projection.operationLogging.isOperationLoggingEnabled(for: other.step),
                            "\(contract.id) enabled unrelated operation \(other.id)."
                        )
                    }
                    XCTAssertEqual(projection.revision, snapshot.revision)
                    revision += 1
                }
            }

            let enabled = try fixture.snapshot(revision: revision, settings: [
                fixture.setting(M18Settings.verboseOperationsLoggingSettingID, true),
                fixture.setting(contract.id, true)
            ])
            let earlierProjection = try M18GlobalConfiguration(
                snapshot: enabled,
                expectedScope: fixture.globalScope,
                expectedRevision: enabled.revision
            )
            let disabledLater = try fixture.snapshot(revision: revision + 1, settings: [
                fixture.setting(M18Settings.verboseOperationsLoggingSettingID, false),
                fixture.setting(contract.id, false)
            ])
            let laterProjection = try M18GlobalConfiguration(
                snapshot: disabledLater,
                expectedScope: fixture.globalScope,
                expectedRevision: disabledLater.revision
            )
            XCTAssertTrue(earlierProjection.operationLogging.isOperationLoggingEnabled(for: contract.step))
            XCTAssertFalse(laterProjection.operationLogging.isOperationLoggingEnabled(for: contract.step))
            XCTAssertEqual(earlierProjection.revision.rawValue, revision)
            XCTAssertEqual(earlierProjection.operationLogging.enabledSteps, Set([contract.step]))
            XCTAssertTrue(laterProjection.operationLogging.enabledSteps.isEmpty)
            revision += 2
        }
    }

    func testEveryOperationUsesSharedNoOpResetAndLiveEffectClassification() throws {
        let fixture = try LoggingSettingsFixture()
        let descriptors = try M18Settings.configurationDescriptors()
        let definitions = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0.definition) })

        for contract in Self.canonicalContracts {
            let id = try SettingID(contract.id)
            let identity = SettingIdentity(id: id, scope: fixture.globalScope)
            let absent = try fixture.snapshot(revision: 100)
            let explicitFalse = try fixture.snapshot(revision: 101, settings: [
                fixture.setting(M18Settings.verboseOperationsLoggingSettingID, true),
                fixture.setting(contract.id, false)
            ])
            let explicitTrue = try fixture.snapshot(revision: 102, settings: [
                fixture.setting(M18Settings.verboseOperationsLoggingSettingID, true),
                fixture.setting(contract.id, true)
            ])

            let falseFromAbsent = try fixture.validate(
                identity: identity,
                action: .set(SettingValue(boolean: false)),
                snapshot: absent,
                definitions: definitions
            )
            XCTAssertTrue(falseFromAbsent.isValid, contract.id)
            XCTAssertEqual(falseFromAbsent.effectiveChangeIDs, [], "Absent false is the accepted default for \(contract.id).")
            XCTAssertEqual(falseFromAbsent.affectedOwners, [])
            XCTAssertEqual(falseFromAbsent.effects, [])
            XCTAssertEqual(falseFromAbsent.proposedSnapshotID?.revision.rawValue, 101)

            let trueFromAbsent = try fixture.validate(
                identity: identity,
                action: .set(SettingValue(boolean: true)),
                snapshot: absent,
                definitions: definitions
            )
            XCTAssertEqual(trueFromAbsent.effectiveChangeIDs, [id], contract.id)
            XCTAssertEqual(trueFromAbsent.affectedOwners, [.diagnostics])
            XCTAssertEqual(trueFromAbsent.effects, [.applyLive])
            XCTAssertEqual(trueFromAbsent.transitions, [.none])

            let falseNoOp = try fixture.validate(
                identity: identity,
                action: .set(SettingValue(boolean: false)),
                snapshot: explicitFalse,
                definitions: definitions
            )
            XCTAssertEqual(falseNoOp.effectiveChangeIDs, [], contract.id)
            XCTAssertEqual(falseNoOp.proposedSnapshotID?.revision.rawValue, 102)

            let trueNoOp = try fixture.validate(
                identity: identity,
                action: .set(SettingValue(boolean: true)),
                snapshot: explicitTrue,
                definitions: definitions
            )
            XCTAssertEqual(trueNoOp.effectiveChangeIDs, [], contract.id)
            XCTAssertEqual(trueNoOp.proposedSnapshotID?.revision.rawValue, 103)

            let resetAbsent = try fixture.validate(
                identity: identity,
                action: .reset,
                snapshot: absent,
                definitions: definitions
            )
            let resetFalse = try fixture.validate(
                identity: identity,
                action: .reset,
                snapshot: explicitFalse,
                definitions: definitions
            )
            let resetTrue = try fixture.validate(
                identity: identity,
                action: .reset,
                snapshot: explicitTrue,
                definitions: definitions
            )
            XCTAssertEqual(resetAbsent.effectiveChangeIDs, [], contract.id)
            XCTAssertEqual(resetFalse.effectiveChangeIDs, [], contract.id)
            XCTAssertEqual(resetTrue.effectiveChangeIDs, [id], contract.id)
            XCTAssertEqual(resetTrue.effects, [.applyLive])
            XCTAssertEqual(resetTrue.transitions, [.none])
            let resetSnapshot = try fixture.snapshot(revision: 103, settings: [
                fixture.setting(M18Settings.verboseOperationsLoggingSettingID, true)
            ])
            XCTAssertEqual(resetTrue.proposedSnapshotID, resetSnapshot.id, contract.id)
            let resetProjection = try M18GlobalConfiguration(
                snapshot: resetSnapshot,
                expectedScope: fixture.globalScope,
                expectedRevision: resetSnapshot.revision
            )
            XCTAssertTrue(resetProjection.operationLogging.masterSwitchEnabled, contract.id)
            XCTAssertFalse(resetProjection.operationLogging.enabledSteps.contains(contract.step), contract.id)
            XCTAssertFalse(resetProjection.operationLogging.isOperationLoggingEnabled(for: contract.step), contract.id)

            let offTransition = try fixture.validate(
                identity: identity,
                action: .set(SettingValue(boolean: false)),
                snapshot: explicitTrue,
                definitions: definitions
            )
            XCTAssertEqual(offTransition.effectiveChangeIDs, [id], contract.id)
            XCTAssertEqual(offTransition.effects, [.applyLive])
            XCTAssertEqual(offTransition.transitions, [.none])
        }
    }

    func testAllOperationLeavesAcceptTypedBooleansAndRejectWrongTypesAtomically() throws {
        let fixture = try LoggingSettingsFixture()
        let current = try fixture.snapshot(revision: 6)
        let schema = try M18Settings.configurationSchema()

        for descriptor in try LoggingSettings.configurationDescriptors() {
            let alias = try XCTUnwrap(descriptor.aliases.first)
            for value in [false, true] {
                let candidate = try fixture.candidate(
                    identifier: alias,
                    value: .boolean(value),
                    basedOn: current
                )
                let result = try schema.validate(
                    candidate,
                    against: current,
                    expectedRevision: current.revision.rawValue,
                    currentGenerations: ContextGenerations(),
                    at: fixture.now
                )
                XCTAssertTrue(result.isValid, "\(descriptor.id.rawValue) should accept Bool.")
                XCTAssertEqual(
                    result.proposedSnapshot?.setting(descriptor.id)?.value,
                    SettingValue(boolean: value)
                )
            }

            let invalidCandidate = try fixture.candidate(
                identifier: alias,
                value: .string("true"),
                basedOn: current
            )
            let invalid = try schema.validate(
                invalidCandidate,
                against: current,
                expectedRevision: current.revision.rawValue,
                currentGenerations: ContextGenerations(),
                at: fixture.now
            )
            XCTAssertFalse(invalid.isValid, descriptor.id.rawValue)
            XCTAssertNil(invalid.proposedSnapshot)
            XCTAssertTrue(invalid.normalizedChanges.isEmpty)
        }
        XCTAssertTrue(current.settings.isEmpty)
        XCTAssertEqual(current.revision.rawValue, 6)
    }

    func testEveryStepAliasMigratesAndUnknownEntriesRemainOpaqueAndInert() throws {
        let fixture = try LoggingSettingsFixture()
        let known = try Self.canonicalContracts.map { contract in
            try M18LegacySettingEntry(
                key: contract.alias,
                value: SettingValue(boolean: contract.migrationValue)
            )
        }
        let unknown = try M18LegacySettingEntry(
            key: "private-unknown-key-sentinel",
            value: SettingValue(string: "private-unknown-value-sentinel")
        )
        let entries = known + [unknown]

        let migrated = try M18Settings.migrateConfiguration(
            entries,
            sourceSchema: .unversionedUserDefaults,
            globalScope: fixture.globalScope
        )
        let repeated = try M18Settings.migrateConfiguration(
            entries,
            sourceSchema: .unversionedUserDefaults,
            globalScope: fixture.globalScope
        )

        XCTAssertEqual(migrated, repeated)
        XCTAssertEqual(migrated.settings.count, LoggingSettings.settingCount)
        let expectedIDs = Self.canonicalContracts.map(\.id).sorted()
        XCTAssertEqual(migrated.settings.map { $0.identity.id.rawValue }, expectedIDs)
        XCTAssertEqual(migrated.unconsumedLegacyEntries, [unknown])
        XCTAssertTrue(migrated.settings.allSatisfy {
            $0.businessOwner == .diagnostics && $0.identity.scope == fixture.globalScope
        })
        for contract in Self.canonicalContracts {
            let id = try SettingID(contract.id)
            XCTAssertEqual(
                migrated.settings.first { $0.identity.id == id }?.value,
                SettingValue(boolean: contract.migrationValue),
                "\(contract.id) must preserve its exact independent migration value."
            )
        }
        let migratedProjectionSnapshot = try fixture.snapshot(revision: 10, settings: migrated.settings + [
            fixture.setting(M18Settings.verboseOperationsLoggingSettingID, true)
        ])
        let migratedProjection = try M18GlobalConfiguration(
            snapshot: migratedProjectionSnapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: migratedProjectionSnapshot.revision
        )
        XCTAssertEqual(
            migratedProjection.operationLogging.enabledSteps,
            Set(Self.canonicalContracts.filter(\.migrationValue).map(\.step))
        )
        for representation in [
            String(describing: unknown), String(reflecting: unknown),
            String(describing: migrated), String(reflecting: migrated)
        ] {
            XCTAssertFalse(representation.contains("private-unknown-key-sentinel"))
            XCTAssertFalse(representation.contains("private-unknown-value-sentinel"))
        }
    }

    func testCompleteLoggingMigrationIsDeterministicAcrossInputPermutations() throws {
        let fixture = try LoggingSettingsFixture()
        let known = try Self.canonicalContracts.map { contract in
            try M18LegacySettingEntry(
                key: contract.alias,
                value: SettingValue(boolean: contract.migrationValue)
            )
        }
        let unknown = [
            try M18LegacySettingEntry(key: "opaque-z", value: SettingValue(string: "value-z")),
            try M18LegacySettingEntry(key: "opaque-a", value: SettingValue(boolean: true))
        ]
        var original: [M18LegacySettingEntry] = []
        for (index, entry) in known.enumerated() {
            original.append(entry)
            if index == 3 || index == 17 {
                original.append(unknown[index == 3 ? 0 : 1])
            }
        }
        let shuffledIndices = original.indices.sorted { lhs, rhs in
            (lhs * 17 + 5) % original.count < (rhs * 17 + 5) % original.count
        }
        let variants = [original, Array(original.reversed()), shuffledIndices.map { original[$0] }]
        let results = try variants.map {
            try M18Settings.migrateConfiguration(
                $0,
                sourceSchema: .version(SettingSchema.v1Version),
                globalScope: fixture.globalScope
            )
        }
        let expected = try XCTUnwrap(results.first)
        for result in results.dropFirst() {
            XCTAssertEqual(result, expected)
            XCTAssertEqual(result.settings, expected.settings)
            XCTAssertEqual(result.unconsumedLegacyEntries, expected.unconsumedLegacyEntries)
            XCTAssertEqual(result.migratedSettingIDs, expected.migratedSettingIDs)
        }
        XCTAssertEqual(expected.unconsumedLegacyEntries.map(\.key), ["opaque-a", "opaque-z"])
        for contract in Self.canonicalContracts {
            let id = try SettingID(contract.id)
            XCTAssertEqual(
                expected.settings.first { $0.identity.id == id }?.value,
                SettingValue(boolean: contract.migrationValue),
                "\(contract.id) changed under migration permutation."
            )
        }
    }

    func testMigrationRejectsWrongTypesDuplicateAliasesAndUnsupportedScopes() throws {
        let fixture = try LoggingSettingsFixture()
        let malformed = try M18LegacySettingEntry(
            key: "Step_backupAppData",
            value: SettingValue(string: "true")
        )
        let conflicting = [
            try M18LegacySettingEntry(key: "SET-139", value: SettingValue(boolean: true)),
            try M18LegacySettingEntry(key: "Step_backupAppData", value: SettingValue(boolean: true))
        ]

        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [malformed],
            sourceSchema: .version(SettingSchema.v1Version),
            globalScope: fixture.globalScope
        ))
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            conflicting,
            sourceSchema: .version(SettingSchema.v1Version),
            globalScope: fixture.globalScope
        ))
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [malformed],
            sourceSchema: .unversionedUserDefaults,
            globalScope: fixture.deviceScope
        ))
    }

    func testMigrationFailureRedactsPrivateLegacyKeyAndValue() throws {
        let fixture = try LoggingSettingsFixture()
        let privateKey = "private-logging-key-sentinel"
        let privateValue = "private-logging-value-sentinel"
        let malformed = try M18LegacySettingEntry(
            key: "Step_backupAppData",
            value: SettingValue(string: privateValue)
        )
        let privateUnknown = try M18LegacySettingEntry(
            key: privateKey,
            value: SettingValue(string: privateValue)
        )

        do {
            _ = try M18Settings.migrateConfiguration(
                [privateUnknown, malformed],
                sourceSchema: .version(SettingSchema.v1Version),
                globalScope: fixture.globalScope
            )
            XCTFail("A recognized alias with an invalid type must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.domain, .configuration)
            XCTAssertEqual(failure.code, .invalidInput)
            for representation in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(representation.contains(privateKey))
                XCTAssertFalse(representation.contains(privateValue))
                XCTAssertFalse(representation.contains("Step_backupAppData"))
            }
        } catch {
            XCTFail("Expected a typed Failure, got \(type(of: error)).")
        }
    }

    func testLegacyAliasRecognitionRemainsCaseSensitive() throws {
        let fixture = try LoggingSettingsFixture()
        let caseVariant = try M18LegacySettingEntry(
            key: "step_backupAppData",
            value: SettingValue(boolean: true)
        )
        let migrated = try M18Settings.migrateConfiguration(
            [caseVariant],
            sourceSchema: .version(SettingSchema.v1Version),
            globalScope: fixture.globalScope
        )

        XCTAssertTrue(migrated.settings.isEmpty)
        XCTAssertEqual(migrated.unconsumedLegacyEntries, [caseVariant])
        XCTAssertTrue(migrated.migratedSettingIDs.isEmpty)
    }

    func testOperationPreferenceChangePlanIsLiveAndScopedToM18() throws {
        let fixture = try LoggingSettingsFixture()
        let current = try fixture.snapshot(revision: 8)
        let settingID = try SettingID("SET-146")
        let context = try fixture.context(revision: current.revision)
        let draft = try ConfigDraft(
            scope: fixture.globalScope,
            baseSnapshotID: current.id,
            context: context,
            changes: [.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: settingID, scope: fixture.globalScope)
            )]
        )
        let definitions = Dictionary(uniqueKeysWithValues:
            try M18Settings.configurationDescriptors().map { ($0.id, $0.definition) }
        )
        let validation = try draft.validate(
            against: current,
            definitions: definitions,
            expectedRevision: current.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: fixture.now
        )
        let plan = try ChangePlan(id: LoggingSettingsFixture.uuid(40), validation: validation)

        XCTAssertTrue(validation.isValid)
        XCTAssertEqual(validation.affectedOwners, [.diagnostics])
        XCTAssertEqual(validation.effects, [.applyLive])
        XCTAssertEqual(validation.transitions, [.none])
        XCTAssertEqual(validation.changes.map { $0.identity.id }, [settingID])
        XCTAssertEqual(current.revision.rawValue, 8)
        XCTAssertTrue(current.settings.isEmpty)
        XCTAssertTrue(plan.requiresExplicitAuthorization)
    }
}

private struct LoggingSettingsFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let globalScope: SettingScope
    let deviceScope: SettingScope

    init() throws {
        let installation = InstallationID(rawValue: Self.uuid(1))
        globalScope = try SettingScope(installationID: installation)
        deviceScope = try SettingScope(installationID: installation, deviceID: DeviceID(rawValue: Self.uuid(2)))
    }

    func snapshot(revision: UInt64, settings: [ConfigurationSetting] = []) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: globalScope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: globalScope,
            settings: settings
        )
    }

    func setting(_ rawID: String, _ value: Bool) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(rawID), scope: globalScope),
            value: SettingValue(boolean: value),
            businessOwner: .diagnostics
        )
    }

    func context(revision: ConfigurationRevision) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: globalScope.identity,
            configurationRevision: revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
    }

    func candidate(
        identifier: String,
        value: SettingCandidateValue,
        basedOn snapshot: ConfigSnapshot
    ) throws -> ConfigurationCandidate {
        let context = try context(revision: snapshot.revision)
        return try ConfigurationCandidate(
            scope: globalScope,
            baseSnapshotID: snapshot.id,
            context: context,
            entries: [SettingCandidateEntry(identifier: identifier, value: value)]
        )
    }

    func validate(
        identity: SettingIdentity,
        action: SettingChangeAction,
        snapshot: ConfigSnapshot,
        definitions: [SettingID: SettingDefinition]
    ) throws -> ConfigurationValidation {
        let draft = try ConfigDraft(
            scope: globalScope,
            baseSnapshotID: snapshot.id,
            context: context(revision: snapshot.revision),
            changes: [SettingChange(identity: identity, action: action)]
        )
        return try draft.validate(
            against: snapshot,
            definitions: definitions,
            expectedRevision: snapshot.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private struct CanonicalLoggingSetting: Hashable {
    let id: String
    let step: M18OperationLoggingStep
    let alias: String
    let migrationValue: Bool
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
