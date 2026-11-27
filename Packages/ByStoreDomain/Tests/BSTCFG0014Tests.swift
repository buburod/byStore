import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0014Tests: XCTestCase {
    func testFourM02DescriptorsMatchTheExactM09ConfigurationContracts() throws {
        let descriptors = try M09Settings.configurationDescriptors()
        XCTAssertEqual(Set(descriptors.map { $0.id.rawValue }), [
            M09Settings.set038, M09Settings.set079, M09Settings.set088, M09Settings.set091
        ])
        XCTAssertFalse(descriptors.contains { $0.id.rawValue == M09Settings.set077 })

        let registry = try M09Settings.configurationRegistry()
        let expected: [(String, String, SettingValueKind, SettingValue, Set<SettingScopeKind>, Bool)] = [
            (M09Settings.set038, "isBetaUpdatesEnabled", .boolean, SettingValue(boolean: false), [.global, .source], true),
            (M09Settings.set079, "betaUdpatesTrack", .string, try SettingValue(string: "nightly"), [.global, .source], true),
            (M09Settings.set088, "responseCachingDisabled", .boolean, SettingValue(boolean: false), [.global, .source], true),
            (M09Settings.set091, "preferredAppSorting", .string, try SettingValue(string: "default"), [.global], false)
        ]
        for (id, alias, kind, defaultValue, scopes, sensitive) in expected {
            let descriptor = try XCTUnwrap(registry.descriptor(for: SettingID(id)))
            XCTAssertEqual(descriptor.aliases, [alias])
            XCTAssertEqual(descriptor.valueKind, kind)
            XCTAssertEqual(descriptor.upstreamDefault, .value(defaultValue))
            XCTAssertEqual(descriptor.acceptedOverride, .absent)
            XCTAssertEqual(descriptor.effectiveDefault, .value(defaultValue))
            XCTAssertEqual(descriptor.businessOwner, .sourcesAndCatalog)
            XCTAssertEqual(descriptor.writer, .configuration)
            XCTAssertEqual(descriptor.scopes, scopes)
            XCTAssertEqual(descriptor.definition.migration, .explicitAliasMapping)
            XCTAssertEqual(descriptor.definition.effect, .applyLive)
            XCTAssertEqual(descriptor.definition.transition, .none)
            XCTAssertEqual(descriptor.isSensitive, sensitive)
            if id == M09Settings.set091 {
                XCTAssertTrue(descriptor.materializesDefault(in: .global))
                XCTAssertFalse(descriptor.materializesDefault(in: .source))
                XCTAssertTrue(descriptor.definition.presenceSensitiveScopes.isEmpty)
            } else {
                XCTAssertTrue(descriptor.materializesDefault(in: .global))
                XCTAssertFalse(descriptor.materializesDefault(in: .source))
                XCTAssertEqual(descriptor.definition.presenceSensitiveScopes, [.source])
            }
        }

        let track = try XCTUnwrap(registry.descriptor(for: SettingID(M09Settings.set079)))
        XCTAssertNil(track.definition.allowedValues, "Existing saved track spellings are accepted by contract.")
        let sorting = try XCTUnwrap(registry.descriptor(for: SettingID(M09Settings.set091)))
        XCTAssertEqual(sorting.definition.allowedValues?.compactMap(\.stringValue).sorted(),
                       ["default", "developer", "lastUpdated", "name"])
    }

    func testM02ChangesAcceptOnlyDeclaredScopesAndExactTypes() throws {
        let fixture = try M09Fixture()
        let registry = try M09Settings.configurationRegistry()
        for descriptor in try M09Settings.configurationDescriptors() {
            let allowed = descriptor.scopes.contains(.global) ? fixture.globalScope : fixture.sourceScope
            let valid = SettingChange(
                identity: SettingIdentity(id: descriptor.id, scope: allowed),
                action: .set(try fixture.value(for: descriptor))
            )
            XCTAssertNil(descriptor.definition.accepts(valid), descriptor.id.rawValue)

            let wrongScope = SettingChange(
                identity: SettingIdentity(id: descriptor.id, scope: fixture.deviceScope),
                action: .set(try fixture.value(for: descriptor))
            )
            XCTAssertEqual(descriptor.definition.accepts(wrongScope), .wrongScope, descriptor.id.rawValue)

            let wrongType = SettingChange(
                identity: SettingIdentity(id: descriptor.id, scope: allowed),
                action: .set(SettingValue(integer: 5))
            )
            XCTAssertEqual(descriptor.definition.accepts(wrongType), .wrongValueType, descriptor.id.rawValue)
            XCTAssertNotNil(registry.descriptor(for: descriptor.id))
        }

        let sorting = try XCTUnwrap(registry.descriptor(for: SettingID(M09Settings.set091)))
        let unsupportedSorting = SettingChange(
            identity: SettingIdentity(id: sorting.id, scope: fixture.globalScope),
            action: .set(try SettingValue(string: "random"))
        )
        XCTAssertEqual(sorting.definition.accepts(unsupportedSorting), .valueNotAllowed)
    }

    func testGlobalProjectionResolvesDefaultsAndRetainsItsExactRevision() throws {
        let fixture = try M09Fixture()
        let snapshot = try fixture.snapshot(scope: fixture.globalScope, revision: 9)
        let projected = try M09GlobalConfiguration(
            snapshot: snapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 9)
        )
        XCTAssertEqual(projected.scope, fixture.globalScope)
        XCTAssertEqual(projected.revision.rawValue, 9)
        XCTAssertFalse(projected.isBetaUpdatesEnabled)
        XCTAssertEqual(projected.betaUpdatesTrack, "nightly")
        XCTAssertFalse(projected.responseCachingDisabled)
        XCTAssertEqual(projected.preferredAppSorting, .default)
    }

    func testSourceOverridesRemainAbsentAcrossUnrelatedNormalizationAndResetToInheritance() throws {
        let fixture = try M09Fixture()
        let schema = try M09Settings.configurationSchema()
        let global = try M09GlobalConfiguration(
            snapshot: fixture.snapshot(
                scope: fixture.globalScope,
                revision: 3,
                settings: [fixture.setting(M09Settings.set038, SettingValue(boolean: true), scope: fixture.globalScope)]
            ),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 3)
        )
        let initialSource = try fixture.snapshot(scope: fixture.sourceScope, revision: 7)
        let now = Date()

        func context(for snapshot: ConfigSnapshot, operation: UInt8) throws -> FrozenContext {
            try FrozenContext(
                operationID: OperationID(rawValue: M09Fixture.uuid(operation)),
                scope: snapshot.scope.identity,
                configurationRevision: snapshot.revision,
                generations: ContextGenerations(),
                deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
                interactionPolicy: .foreground
            )
        }

        let unrelatedCandidate = try ConfigurationCandidate(
            scope: fixture.sourceScope,
            baseSnapshotID: initialSource.id,
            context: context(for: initialSource, operation: 1),
            entries: [SettingCandidateEntry(identifier: M09Settings.set088, value: .boolean(true))]
        )
        let unrelatedResult = try schema.validate(
            unrelatedCandidate,
            against: initialSource,
            expectedRevision: initialSource.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
        XCTAssertTrue(unrelatedResult.isValid)
        let normalizedUnrelated = try XCTUnwrap(unrelatedResult.proposedSnapshot)
        XCTAssertEqual(normalizedUnrelated.setting(try SettingID(M09Settings.set088))?.value, SettingValue(boolean: true))
        XCTAssertNil(normalizedUnrelated.setting(try SettingID(M09Settings.set038)))
        XCTAssertNil(normalizedUnrelated.setting(try SettingID(M09Settings.set079)))
        let inheritedAfterUnrelatedChange = try M09ResolvedSourceConfiguration(
            global: global,
            source: M09SourceOverrides(
                snapshot: normalizedUnrelated,
                expectedScope: fixture.sourceScope,
                expectedRevision: normalizedUnrelated.revision
            )
        )
        XCTAssertTrue(inheritedAfterUnrelatedChange.isBetaUpdatesEnabled)

        let defaultGlobal = try M09GlobalConfiguration(
            snapshot: fixture.snapshot(scope: fixture.globalScope, revision: 4),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 4)
        )
        XCTAssertFalse(defaultGlobal.isBetaUpdatesEnabled)
        let equalInheritedCandidate = try ConfigurationCandidate(
            scope: fixture.sourceScope,
            baseSnapshotID: initialSource.id,
            context: context(for: initialSource, operation: 5),
            entries: [SettingCandidateEntry(identifier: M09Settings.set038, value: .boolean(false))]
        )
        let equalInheritedResult = try schema.validate(
            equalInheritedCandidate,
            against: initialSource,
            expectedRevision: initialSource.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
        let equalInheritedSnapshot = try XCTUnwrap(equalInheritedResult.proposedSnapshot)
        let equalInheritedOverrides = try M09SourceOverrides(
            snapshot: equalInheritedSnapshot,
            expectedScope: fixture.sourceScope,
            expectedRevision: equalInheritedSnapshot.revision
        )
        XCTAssertFalse(try M09ResolvedSourceConfiguration(
            global: defaultGlobal,
            source: equalInheritedOverrides
        ).isBetaUpdatesEnabled, "An explicit value equal to its inherited value remains explicit.")
        XCTAssertFalse(try M09ResolvedSourceConfiguration(
            global: global,
            source: equalInheritedOverrides
        ).isBetaUpdatesEnabled, "A later parent change does not overwrite the explicit source choice.")
        XCTAssertTrue(try M09ResolvedSourceConfiguration(
            global: global,
            source: M09SourceOverrides(
                snapshot: initialSource,
                expectedScope: fixture.sourceScope,
                expectedRevision: initialSource.revision
            )
        ).isBetaUpdatesEnabled, "Without the explicit override, the later parent value is inherited.")

        let definitions = Dictionary(uniqueKeysWithValues: schema.registry.descriptors.map { ($0.id, $0.definition) })
        let betaID = try SettingID(M09Settings.set038)
        let betaIdentity = SettingIdentity(id: betaID, scope: fixture.sourceScope)
        let matchingParentDraft = try ConfigDraft(
            scope: fixture.sourceScope,
            baseSnapshotID: initialSource.id,
            context: context(for: initialSource, operation: 6),
            changes: [.set(SettingValue(boolean: false), for: betaIdentity)]
        )
        let matchingParentValidation = try matchingParentDraft.validate(
            against: initialSource,
            definitions: definitions,
            expectedRevision: initialSource.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
        XCTAssertEqual(matchingParentValidation.effectiveChangeIDs, [betaID])
        XCTAssertEqual(matchingParentValidation.effects, [.applyLive])

        let equalToDefaultContext = try context(for: initialSource, operation: 2)
        let equalToDefaultDraft = try ConfigDraft(
            scope: fixture.sourceScope,
            baseSnapshotID: initialSource.id,
            context: equalToDefaultContext,
            changes: [.set(SettingValue(boolean: false), for: betaIdentity)]
        )
        let equalToDefaultValidation = try equalToDefaultDraft.validate(
            against: initialSource,
            definitions: definitions,
            expectedRevision: initialSource.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
        XCTAssertTrue(equalToDefaultValidation.isValid)
        XCTAssertEqual(equalToDefaultValidation.effectiveChangeIDs, [betaID])
        XCTAssertEqual(equalToDefaultValidation.affectedOwners, [.sourcesAndCatalog])
        XCTAssertEqual(equalToDefaultValidation.effects, [.applyLive])

        let explicitFalseCandidate = try ConfigurationCandidate(
            scope: fixture.sourceScope,
            baseSnapshotID: initialSource.id,
            context: context(for: initialSource, operation: 3),
            entries: [SettingCandidateEntry(identifier: M09Settings.set038, value: .boolean(false))]
        )
        let explicitFalseResult = try schema.validate(
            explicitFalseCandidate,
            against: initialSource,
            expectedRevision: initialSource.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
        let explicitFalseSnapshot = try XCTUnwrap(explicitFalseResult.proposedSnapshot)
        XCTAssertFalse(try M09ResolvedSourceConfiguration(
            global: global,
            source: M09SourceOverrides(
                snapshot: explicitFalseSnapshot,
                expectedScope: fixture.sourceScope,
                expectedRevision: explicitFalseSnapshot.revision
            )
        ).isBetaUpdatesEnabled)

        let explicitFalse = try fixture.snapshot(
            scope: fixture.sourceScope,
            revision: 8,
            settings: [fixture.setting(M09Settings.set038, SettingValue(boolean: false), scope: fixture.sourceScope)]
        )
        let resetContext = try context(for: explicitFalse, operation: 4)
        let resetDraft = try ConfigDraft(
            scope: fixture.sourceScope,
            baseSnapshotID: explicitFalse.id,
            context: resetContext,
            changes: [.reset(betaIdentity)]
        )
        let resetValidation = try resetDraft.validate(
            against: explicitFalse,
            definitions: definitions,
            expectedRevision: explicitFalse.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
        XCTAssertTrue(resetValidation.isValid)
        XCTAssertEqual(resetValidation.effectiveChangeIDs, [betaID])
        XCTAssertEqual(resetValidation.effects, [.applyLive])

        let resetCandidate = try ConfigurationCandidate(
            scope: fixture.sourceScope,
            baseSnapshotID: explicitFalse.id,
            context: resetContext,
            entries: [SettingCandidateEntry.reset(M09Settings.set038)]
        )
        let resetResult = try schema.validate(
            resetCandidate,
            against: explicitFalse,
            expectedRevision: explicitFalse.revision.rawValue,
            currentGenerations: ContextGenerations(),
            at: now
        )
        let resetSnapshot = try XCTUnwrap(resetResult.proposedSnapshot)
        XCTAssertNil(resetSnapshot.setting(betaID))
        XCTAssertTrue(try M09ResolvedSourceConfiguration(
            global: global,
            source: M09SourceOverrides(
                snapshot: resetSnapshot,
                expectedScope: fixture.sourceScope,
                expectedRevision: resetSnapshot.revision
            )
        ).isBetaUpdatesEnabled)
    }

    func testTypedGlobalAndSourceOverridesRoundTripIntoAnImmutableOwnerProjection() throws {
        let fixture = try M09Fixture()
        let globalRows = [
            try fixture.setting(M09Settings.set038, SettingValue(boolean: true), scope: fixture.globalScope),
            try fixture.setting(M09Settings.set079, SettingValue(string: "custom-track"), scope: fixture.globalScope),
            try fixture.setting(M09Settings.set088, SettingValue(boolean: true), scope: fixture.globalScope),
            try fixture.setting(M09Settings.set091, SettingValue(string: "developer"), scope: fixture.globalScope)
        ]
        let sourceRows = [
            try fixture.setting(M09Settings.set038, SettingValue(boolean: false), scope: fixture.sourceScope),
            try fixture.setting(M09Settings.set079, SettingValue(string: "nightly"), scope: fixture.sourceScope)
        ]
        let global = try M09GlobalConfiguration(
            snapshot: fixture.snapshot(scope: fixture.globalScope, revision: 12, settings: globalRows),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 12)
        )
        let source = try M09SourceOverrides(
            snapshot: fixture.snapshot(scope: fixture.sourceScope, revision: 4, settings: sourceRows),
            expectedScope: fixture.sourceScope,
            expectedRevision: ConfigurationRevision(rawValue: 4)
        )
        let resolved = try M09ResolvedSourceConfiguration(global: global, source: source)
        XCTAssertEqual(resolved.sourceScope, fixture.sourceScope)
        XCTAssertEqual(resolved.globalRevision.rawValue, 12)
        XCTAssertEqual(resolved.sourceRevision.rawValue, 4)
        XCTAssertFalse(resolved.isBetaUpdatesEnabled)
        XCTAssertEqual(resolved.betaUpdatesTrack, "nightly")
        XCTAssertTrue(resolved.responseCachingDisabled, "Absent source override inherits the global value.")
        XCTAssertEqual(resolved.preferredAppSorting, M09AppSorting.developer)

        XCTAssertEqual(global.isBetaUpdatesEnabled, true, "The frozen global projection is unchanged.")
        XCTAssertEqual(source.isBetaUpdatesEnabled, false)
    }

    func testSourceProjectionKeepsMissingOverridesAbsentAndRejectsOtherInstallations() throws {
        let fixture = try M09Fixture()
        let global = try M09GlobalConfiguration(
            snapshot: fixture.snapshot(scope: fixture.globalScope, revision: 1),
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 1)
        )
        let source = try M09SourceOverrides(
            snapshot: fixture.snapshot(scope: fixture.sourceScope, revision: 2),
            expectedScope: fixture.sourceScope,
            expectedRevision: ConfigurationRevision(rawValue: 2)
        )
        XCTAssertNil(source.isBetaUpdatesEnabled)
        XCTAssertNil(source.betaUpdatesTrack)
        XCTAssertNil(source.responseCachingDisabled)
        let resolved = try M09ResolvedSourceConfiguration(global: global, source: source)
        XCTAssertFalse(resolved.isBetaUpdatesEnabled)
        XCTAssertEqual(resolved.betaUpdatesTrack, "nightly")
        XCTAssertFalse(resolved.responseCachingDisabled)

        let otherInstall = try M09Fixture(installation: M09Fixture.uuid(99))
        let otherSource = try M09SourceOverrides(
            snapshot: otherInstall.snapshot(scope: otherInstall.sourceScope, revision: 2),
            expectedScope: otherInstall.sourceScope,
            expectedRevision: ConfigurationRevision(rawValue: 2)
        )
        XCTAssertThrowsError(try M09ResolvedSourceConfiguration(global: global, source: otherSource)) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }
    }

    func testPublicProjectionLoadsOnlyThroughConfigurationPortAndRejectsStaleScopeRevisionAndSchema() async throws {
        let fixture = try M09Fixture()
        let valid = try fixture.snapshot(scope: fixture.globalScope, revision: 3)
        let port = M09ConfigurationPortStub(snapshots: [fixture.globalScope: valid])
        let loaded = try await M09Settings.loadGlobalConfiguration(
            from: port,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 3)
        )
        XCTAssertEqual(loaded.revision.rawValue, 3)

        do {
            _ = try await M09Settings.loadGlobalConfiguration(
                from: port,
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 4)
            )
            XCTFail("A stale revision must be rejected.")
        } catch {
            XCTAssertEqual((error as? Failure)?.classification.code, .staleGeneration)
        }

        do {
            _ = try await M09Settings.loadGlobalConfiguration(
                from: port,
                expectedScope: fixture.sourceScope,
                expectedRevision: ConfigurationRevision(rawValue: 3)
            )
            XCTFail("A source scope cannot be loaded as global configuration.")
        } catch {
            XCTAssertEqual((error as? Failure)?.classification.code, .invalidInput)
        }

        let wrongSchema = try fixture.snapshot(scope: fixture.globalScope, revision: 3, schemaVersion: 2)
        let wrongSchemaPort = M09ConfigurationPortStub(snapshots: [fixture.globalScope: wrongSchema])
        do {
            _ = try await M09Settings.loadGlobalConfiguration(
                from: wrongSchemaPort,
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 3)
            )
            XCTFail("An incompatible schema must be rejected.")
        } catch {
            XCTAssertEqual((error as? Failure)?.classification.code, .staleGeneration)
        }
    }

    func testCancelledGlobalProjectionAfterSnapshotReadDoesNotConstructAnOwnerProjection() async throws {
        let fixture = try M09Fixture()
        let snapshot = try fixture.snapshot(scope: fixture.globalScope, revision: 6)
        let port = M09SnapshotGatePort(snapshot: snapshot)
        let task = Task {
            try await M09Settings.loadGlobalConfiguration(
                from: port,
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 6)
            )
        }

        await port.waitUntilSnapshotIsRequested()
        task.cancel()
        await port.releaseSnapshot()

        do {
            _ = try await task.value
            XCTFail("A cancelled read must not produce a projected configuration.")
        } catch is CancellationError {
            // The snapshot read completed, then the loader's cancellation check rejected delivery.
        } catch {
            XCTFail("Expected cancellation, got \(type(of: error)).")
        }
        let snapshotReadCount = await port.snapshotReadCount()
        let mutationAttemptCount = await port.mutationAttemptCount()
        XCTAssertEqual(snapshotReadCount, 1)
        XCTAssertEqual(mutationAttemptCount, 0)
    }

    func testCancelledSourceProjectionAfterSnapshotReadDoesNotConstructAnOwnerProjection() async throws {
        let fixture = try M09Fixture()
        let snapshot = try fixture.snapshot(scope: fixture.sourceScope, revision: 6)
        let port = M09SnapshotGatePort(snapshot: snapshot)
        let task = Task {
            try await M09Settings.loadSourceOverrides(
                from: port,
                expectedScope: fixture.sourceScope,
                expectedRevision: ConfigurationRevision(rawValue: 6)
            )
        }

        await port.waitUntilSnapshotIsRequested()
        task.cancel()
        await port.releaseSnapshot()

        do {
            _ = try await task.value
            XCTFail("A cancelled source read must not produce a projection.")
        } catch is CancellationError {
            // The source read completed, then the loader's cancellation check rejected delivery.
        } catch {
            XCTFail("Expected cancellation, got \(type(of: error)).")
        }
        let snapshotReadCount = await port.snapshotReadCount()
        let mutationAttemptCount = await port.mutationAttemptCount()
        XCTAssertEqual(snapshotReadCount, 1)
        XCTAssertEqual(mutationAttemptCount, 0)
    }

    func testCancellationBeforeGlobalReadDoesNotCallConfigurationPort() async throws {
        let fixture = try M09Fixture()
        let snapshot = try fixture.snapshot(scope: fixture.globalScope, revision: 6)
        let port = M09SnapshotGatePort(snapshot: snapshot)
        let startGate = M09InvocationGate()
        let task = Task {
            await startGate.pauseUntilReleased()
            return try await M09Settings.loadGlobalConfiguration(
                from: port,
                expectedScope: fixture.globalScope,
                expectedRevision: ConfigurationRevision(rawValue: 6)
            )
        }

        await startGate.waitUntilPaused()
        task.cancel()
        await startGate.release()

        do {
            _ = try await task.value
            XCTFail("A task cancelled before the global read must not produce a projection.")
        } catch is CancellationError {
            // Cancellation was observed before entering the configuration port.
        } catch {
            XCTFail("Expected cancellation, got \(type(of: error)).")
        }
        let snapshotReadCount = await port.snapshotReadCount()
        let mutationAttemptCount = await port.mutationAttemptCount()
        XCTAssertEqual(snapshotReadCount, 0)
        XCTAssertEqual(mutationAttemptCount, 0)
    }

    func testCancellationBeforeSourceReadDoesNotCallConfigurationPort() async throws {
        let fixture = try M09Fixture()
        let snapshot = try fixture.snapshot(scope: fixture.sourceScope, revision: 6)
        let port = M09SnapshotGatePort(snapshot: snapshot)
        let startGate = M09InvocationGate()
        let task = Task {
            await startGate.pauseUntilReleased()
            return try await M09Settings.loadSourceOverrides(
                from: port,
                expectedScope: fixture.sourceScope,
                expectedRevision: ConfigurationRevision(rawValue: 6)
            )
        }

        await startGate.waitUntilPaused()
        task.cancel()
        await startGate.release()

        do {
            _ = try await task.value
            XCTFail("A task cancelled before the source read must not produce a projection.")
        } catch is CancellationError {
            // Cancellation was observed before entering the configuration port.
        } catch {
            XCTFail("Expected cancellation, got \(type(of: error)).")
        }
        let snapshotReadCount = await port.snapshotReadCount()
        let mutationAttemptCount = await port.mutationAttemptCount()
        XCTAssertEqual(snapshotReadCount, 0)
        XCTAssertEqual(mutationAttemptCount, 0)
    }

    func testUncancelledPublicGlobalAndSourceProjectionReadsSucceedIndependently() async throws {
        let fixture = try M09Fixture()
        let globalSnapshot = try fixture.snapshot(scope: fixture.globalScope, revision: 6)
        let sourceSnapshot = try fixture.snapshot(scope: fixture.sourceScope, revision: 7)
        let port = M09ConfigurationPortStub(snapshots: [
            fixture.globalScope: globalSnapshot,
            fixture.sourceScope: sourceSnapshot
        ])

        let global = try await M09Settings.loadGlobalConfiguration(
            from: port,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 6)
        )
        let source = try await M09Settings.loadSourceOverrides(
            from: port,
            expectedScope: fixture.sourceScope,
            expectedRevision: ConfigurationRevision(rawValue: 7)
        )

        XCTAssertEqual(global.scope, fixture.globalScope)
        XCTAssertEqual(global.revision.rawValue, 6)
        XCTAssertEqual(source.scope, fixture.sourceScope)
        XCTAssertEqual(source.revision.rawValue, 7)
        XCTAssertNil(source.isBetaUpdatesEnabled)
    }

    func testConfigurationMigrationMapsExactAliasesAndPreservesUnknownEntriesDeterministically() throws {
        let fixture = try M09Fixture()
        let entries = [
            try M09LegacySettingEntry(key: M09Settings.betaUpdatesLegacyAlias, value: SettingValue(boolean:true)),
            try M09LegacySettingEntry(key: M09Settings.betaUpdatesTrackLegacyAlias, value: SettingValue(string:"experimental")),
            try M09LegacySettingEntry(key: M09Settings.responseCachingDisabledLegacyAlias, value: SettingValue(boolean:false)),
            try M09LegacySettingEntry(key: M09Settings.preferredAppSortingLegacyAlias, value: SettingValue(string:"name")),
            try M09LegacySettingEntry(key: "opaque-private-key", value: SettingValue(string:"opaque-private-value"))
        ]
        let original = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: entries
        )
        let reversed = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: entries.reversed()
        )
        let shuffled = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: [entries[2], entries[4], entries[0], entries[3], entries[1]]
        )
        XCTAssertEqual(original, reversed)
        XCTAssertEqual(original, shuffled)
        XCTAssertEqual(original.schemaVersion, SettingSchema.v1Version)
        XCTAssertEqual(original.settings.map { $0.identity.id.rawValue }, [
            M09Settings.set038, M09Settings.set079, M09Settings.set088, M09Settings.set091
        ])
        XCTAssertEqual(
            original.settings.map { $0.businessOwner },
            Array(repeating: ConfigurationModule.sourcesAndCatalog, count: 4)
        )
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.key), ["opaque-private-key"])
        XCTAssertEqual(original.unconsumedLegacyEntries[0].value, try SettingValue(string: "opaque-private-value"))
    }

    func testMigrationRejectsWrongTypesDuplicateAliasesUnsupportedVersionsAndWrongSourceProvenance() throws {
        let fixture = try M09Fixture()
        let wrongType = [try M09LegacySettingEntry(key: M09Settings.betaUpdatesLegacyAlias, value: SettingValue(string:"true"))]
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: wrongType
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        let duplicateAlias = [
            try M09LegacySettingEntry(key: M09Settings.betaUpdatesLegacyAlias, value: SettingValue(boolean:true)),
            try M09LegacySettingEntry(key: M09Settings.betaUpdatesLegacyAlias, value: SettingValue(boolean:false))
        ]
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: duplicateAlias
        ))

        let unsupported = [try M09LegacySettingEntry(key: M09Settings.betaUpdatesLegacyAlias, value: SettingValue(boolean:true))]
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .version(99), targetScope: fixture.globalScope, entries: unsupported
        ))
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.sourceScope, entries: unsupported
        ))

        let foreign = try M09LegacySettingEntry(
            key: M09Settings.betaUpdatesLegacyAlias,
            value: SettingValue(boolean:true),
            sourceScopeProvenance: fixture.otherSourceScope
        )
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.sourceScope, entries: [foreign]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }

        let absentProvenance = try M09LegacySettingEntry(
            key: M09Settings.betaUpdatesLegacyAlias,
            value: SettingValue(boolean:true)
        )
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.sourceScope, entries: [absentProvenance]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testUnknownLegacySortingTrackMapsToSourceDefaultButWrongTypeFails() throws {
        let fixture = try M09Fixture()
        let migrated = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: [try M09LegacySettingEntry(
                key: M09Settings.preferredAppSortingLegacyAlias,
                value: SettingValue(string:"removed-source-value")
            )]
        )
        XCTAssertEqual(migrated.settings.first?.value, try SettingValue(string: "default"))

        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: [try M09LegacySettingEntry(
                key: M09Settings.preferredAppSortingLegacyAlias,
                value: SettingValue(boolean:true)
            )]
        ))
    }

    func testSourceMigrationRequiresExactScopeProvenanceAndNeverAppliesGlobalOnlySorting() throws {
        let fixture = try M09Fixture()
        let exact = try M09LegacySettingEntry(
            key: M09Settings.betaUpdatesLegacyAlias,
            value: SettingValue(boolean:true),
            sourceScopeProvenance: fixture.sourceScope
        )
        let migrated = try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.sourceScope, entries: [exact]
        )
        XCTAssertEqual(migrated.settings.count, 1)
        XCTAssertEqual(migrated.settings[0].identity.scope, fixture.sourceScope)

        let sorting = try M09LegacySettingEntry(
            key: M09Settings.preferredAppSortingLegacyAlias,
            value: SettingValue(string:"name"),
            sourceScopeProvenance: fixture.sourceScope
        )
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.sourceScope, entries: [sorting]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testMigrationIncludesSemanticRetainedScopeProvenanceInTheSharedAggregateBudget() throws {
        let fixture = try M09Fixture()
        let provenanceBytes = fixture.sourceScope.identity.installationID.rawValue.uuidString.utf8.count
            + (fixture.sourceScope.identity.sourceID?.rawValue.uuidString.utf8.count ?? 0)
        let entryCount = 16
        var entries: [M09LegacySettingEntry] = []
        var used = 0
        for index in 0..<(entryCount - 1) {
            let key = "unknown-\(index)"
            let value = try SettingValue(string: String(repeating: "x", count: SettingValue.maximumStringBytes))
            entries.append(try M09LegacySettingEntry(key: key, value: value, sourceScopeProvenance: fixture.sourceScope))
            used += key.utf8.count + SettingValue.maximumStringBytes + provenanceBytes
        }
        let lastKey = "unknown-final"
        let remaining = ConfigSnapshot.maximumCompatibilityBytes - used - lastKey.utf8.count - provenanceBytes
        XCTAssertGreaterThanOrEqual(remaining, 0)
        XCTAssertLessThanOrEqual(remaining, SettingValue.maximumStringBytes)
        entries.append(try M09LegacySettingEntry(
            key: lastKey,
            value: SettingValue(string: String(repeating: "x", count: remaining)),
            sourceScopeProvenance: fixture.sourceScope
        ))

        let exact = try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.sourceScope, entries: entries
        )
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, entryCount)

        let overBudgetEntries = Array(entries.dropLast()) + [try M09LegacySettingEntry(
            key: lastKey,
            value: SettingValue(string: String(repeating: "x", count: remaining + 1)),
            sourceScopeProvenance: fixture.sourceScope
        )]
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.sourceScope, entries: overBudgetEntries
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testMigrationSemanticProvenanceBudgetSupportsMixedEntriesAndStablePermutations() throws {
        let fixture = try M09Fixture()
        let provenanceBytes = fixture.globalScope.identity.installationID.rawValue.uuidString.utf8.count
        let count = 16
        var entries: [M09LegacySettingEntry] = []
        var used = 0
        for index in 0..<(count - 1) {
            let key = index == 0 ? "opaque-\\\"\\\\escaped" : "opaque-\(index)"
            let hasProvenance = index.isMultiple(of: 2)
            let provenanceBytesForEntry = hasProvenance ? provenanceBytes : 0
            let value = try SettingValue(string: String(repeating: "é", count: SettingValue.maximumStringBytes / 2))
            entries.append(try M09LegacySettingEntry(
                key: key,
                value: value,
                sourceScopeProvenance: hasProvenance ? fixture.globalScope : nil
            ))
            used += key.utf8.count + value.boundedUTF8ByteCount + provenanceBytesForEntry
        }
        let finalKey = "opaque-final"
        let finalProvenanceBytes = provenanceBytes
        let finalValueBytes = ConfigSnapshot.maximumCompatibilityBytes
            - used - finalKey.utf8.count - finalProvenanceBytes
        XCTAssertGreaterThanOrEqual(finalValueBytes, 0)
        XCTAssertLessThanOrEqual(finalValueBytes, SettingValue.maximumStringBytes)
        entries.append(try M09LegacySettingEntry(
            key: finalKey,
            value: SettingValue(string: String(repeating: "x", count: finalValueBytes)),
            sourceScopeProvenance: fixture.globalScope
        ))

        let original = try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: entries
        )
        let reversed = try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: Array(entries.reversed())
        )
        let shuffled = try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope,
            entries: [entries[9], entries[2], entries[14], entries[0], entries[7], entries[12], entries[3], entries[15],
                      entries[5], entries[10], entries[1], entries[13], entries[6], entries[8], entries[4], entries[11]]
        )
        XCTAssertEqual(original, reversed)
        XCTAssertEqual(original, shuffled)
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.key), original.unconsumedLegacyEntries.map(\.key).sorted())
    }

    func testOwnerV1MigrationAppliesSharedSemanticCompatibilityBudget() throws {
        let fixture = try M09Fixture()
        let count = 16
        var entries: [M09OwnerLegacySettingEntry] = []
        var used = 0
        for index in 0..<(count - 1) {
            let key = "opaque-owner-\(index)"
            let value = try SettingValue(string: String(repeating: "x", count: SettingValue.maximumStringBytes))
            entries.append(try M09OwnerLegacySettingEntry(key: key, value: value))
            used += key.utf8.count + value.boundedUTF8ByteCount
        }
        let finalKey = "opaque-owner-final"
        let remaining = ConfigSnapshot.maximumCompatibilityBytes - used - finalKey.utf8.count
        XCTAssertGreaterThanOrEqual(remaining, 0)
        XCTAssertLessThanOrEqual(remaining, SettingValue.maximumStringBytes)
        entries.append(try M09OwnerLegacySettingEntry(
            key: finalKey,
            value: SettingValue(string: String(repeating: "x", count: remaining))
        ))

        let exact = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: entries
        )
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, count)

        let over = Array(entries.dropLast()) + [try M09OwnerLegacySettingEntry(
            key: finalKey,
            value: SettingValue(string: String(repeating: "x", count: remaining + 1))
        )]
        XCTAssertThrowsError(try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: over
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testMigrationEntryAndValueLimitsAcceptExactMaximumAndRejectOneOver() throws {
        let fixture = try M09Fixture()
        let exactEntries = try (0..<ConfigSnapshot.maximumCompatibilityEntries).map { index in
            try M09LegacySettingEntry(key: "opaque-\(index)", value: SettingValue(boolean: false))
        }
        let exact = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: exactEntries
        )
        XCTAssertEqual(exact.unconsumedLegacyEntries.count, ConfigSnapshot.maximumCompatibilityEntries)

        let tooManyEntries = exactEntries + [try M09LegacySettingEntry(key: "opaque-over", value: SettingValue(boolean: false))]
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: tooManyEntries
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }

        let maximumString = String(repeating: "s", count: SettingValue.maximumStringBytes)
        let maximumValue = try SettingValue(string: maximumString)
        let migratedMaximum = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: [try M09LegacySettingEntry(key: M09Settings.betaUpdatesTrackLegacyAlias, value: maximumValue)]
        )
        XCTAssertEqual(migratedMaximum.settings.first?.value, maximumValue)
        XCTAssertThrowsError(try SettingValue(string: maximumString + "s"))

        let maximumList = try SettingValue(stringList: (0..<SettingValue.maximumListCount).map { "source-\($0)" })
        let ownerMigration = try M09Settings.migrateOwnerState(
            sourceSchema: .unversionedUserDefaults,
            targetScope: fixture.globalScope,
            entries: [try M09OwnerLegacySettingEntry(
                key: M09Settings.defaultSourceIDsLegacyAlias,
                value: maximumList
            )]
        )
        XCTAssertEqual(ownerMigration.state.defaultSourceIDsHint?.count, SettingValue.maximumListCount)
        XCTAssertThrowsError(try SettingValue(stringList: Array(repeating: "source", count: SettingValue.maximumListCount + 1)))
        XCTAssertThrowsError(try SettingValue(stringList: [String(repeating: "i", count: SettingValue.maximumStringBytes + 1)]))
    }

    func testSet077IsM09OwnedGlobalOwnerStateAndRevalidatesSourceHints() throws {
        let fixture = try M09Fixture()
        let descriptor = try M09Settings.ownerStateDescriptor()
        XCTAssertEqual(descriptor.id.rawValue, M09Settings.set077)
        XCTAssertEqual(descriptor.alias, "defaultSourceIDs")
        XCTAssertEqual(descriptor.valueKind, .stringList)
        XCTAssertNil(descriptor.defaultValue)
        XCTAssertEqual(descriptor.businessOwner, .sourcesAndCatalog)
        XCTAssertEqual(descriptor.writer, .sourcesAndCatalog)
        XCTAssertEqual(descriptor.scope, .global)
        XCTAssertEqual(descriptor.migration, .ownerReconstruction)
        XCTAssertEqual(descriptor.effect, .ownerManaged)
        XCTAssertEqual(descriptor.transition, .none)

        let entries = [try M09OwnerLegacySettingEntry(
            key: M09Settings.defaultSourceIDsLegacyAlias,
            value: SettingValue(stringList:["source-a", "source-b"])
        )]
        let migrated = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: entries
        )
        XCTAssertEqual(migrated.state.defaultSourceIDsHint, ["source-a", "source-b"])
        XCTAssertTrue(migrated.state.requiresCurrentSourceValidation)
        XCTAssertEqual(migrated.state.scope, fixture.globalScope)
        XCTAssertEqual(migrated.state.schemaVersion, 1)

        let absent = try M09Settings.migrateOwnerState(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: []
        )
        XCTAssertNil(absent.state.defaultSourceIDsHint)
        XCTAssertFalse(absent.state.requiresCurrentSourceValidation)
        XCTAssertThrowsError(try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.sourceScope, entries: entries
        ))
        XCTAssertThrowsError(try M09Settings.migrateOwnerState(
            sourceSchema: .version(2), targetScope: fixture.globalScope, entries: entries
        ))
        XCTAssertThrowsError(try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope,
            entries: [try M09OwnerLegacySettingEntry(key: "defaultSourceIDs", value: SettingValue(boolean:true))]
        ))
    }

    func testSet077UnprovenancedIdentifiersRemainDestinationScopedHintsOnly() throws {
        let origin = try M09Fixture(installation: M09Fixture.uuid(41))
        let destination = try M09Fixture(installation: M09Fixture.uuid(42))
        XCTAssertNotEqual(origin.installationID, destination.installationID)

        // The legacy UserDefaults value contains no origin-installation provenance. The accepted
        // migration boundary is the destination installation's owner store; the value is retained
        // only as a hint which still requires validation against that installation's current
        // source registry. It cannot establish availability, trust, selection, or an operation.
        let entry = try M09OwnerLegacySettingEntry(
            key: M09Settings.defaultSourceIDsLegacyAlias,
            value: SettingValue(stringList: ["unverified-origin-source"])
        )
        let migrated = try M09Settings.migrateOwnerState(
            sourceSchema: .unversionedUserDefaults,
            targetScope: destination.globalScope,
            entries: [entry]
        )

        XCTAssertEqual(migrated.state.scope, destination.globalScope)
        XCTAssertNotEqual(migrated.state.scope, origin.globalScope)
        XCTAssertEqual(migrated.state.defaultSourceIDsHint, ["unverified-origin-source"])
        XCTAssertTrue(migrated.state.requiresCurrentSourceValidation)
        XCTAssertFalse(try M09Settings.configurationDescriptors().contains { $0.id.rawValue == M09Settings.set077 })
        XCTAssertFalse(String(describing: migrated.state).contains("unverified-origin-source"))
        XCTAssertFalse(String(reflecting: migrated.state).contains("unverified-origin-source"))
    }

    func testOwnerV1MigrationPreservesOpaqueUnknownEntriesAndIsDeterministic() throws {
        let fixture = try M09Fixture()
        let recognized = try M09OwnerLegacySettingEntry(
            key: M09Settings.defaultSourceIDsLegacyAlias,
            value: SettingValue(stringList: ["unverified-source-a", "unavailable-source-b"])
        )
        let unknownA = try M09OwnerLegacySettingEntry(key: "private-unknown-a", value: SettingValue(string: "opaque-a"))
        let unknownB = try M09OwnerLegacySettingEntry(key: "private-unknown-b", value: SettingValue(string: "opaque-b"))
        let entries = [unknownB, recognized, unknownA]
        let original = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: entries
        )
        let reversed = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: Array(entries.reversed())
        )
        let shuffled = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope,
            entries: [recognized, unknownB, unknownA]
        )
        let repeated = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: entries
        )

        XCTAssertEqual(original, reversed)
        XCTAssertEqual(original, shuffled)
        XCTAssertEqual(original, repeated)
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.key), ["private-unknown-a", "private-unknown-b"])
        XCTAssertEqual(original.unconsumedLegacyEntries.map(\.value), [
            try SettingValue(string: "opaque-a"), try SettingValue(string: "opaque-b")
        ])
        XCTAssertEqual(original.state.defaultSourceIDsHint, ["unverified-source-a", "unavailable-source-b"])
        XCTAssertTrue(original.state.requiresCurrentSourceValidation)
        XCTAssertEqual(original.state.scope, fixture.globalScope)
        XCTAssertFalse(try M09Settings.configurationDescriptors().contains { $0.id.rawValue == M09Settings.set077 })
    }

    func testOwnerV1MigrationPreservesNilEmptyAndNonemptyListSemantics() throws {
        let fixture = try M09Fixture()
        let absent = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: []
        )
        let empty = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope,
            entries: [try M09OwnerLegacySettingEntry(
                key: M09Settings.defaultSourceIDsLegacyAlias,
                value: SettingValue(stringList: [])
            )]
        )
        let nonempty = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope,
            entries: [try M09OwnerLegacySettingEntry(
                key: M09Settings.defaultSourceIDsLegacyAlias,
                value: SettingValue(stringList: ["unverified-source"])
            )]
        )

        XCTAssertNil(absent.state.defaultSourceIDsHint)
        XCTAssertFalse(absent.state.requiresCurrentSourceValidation)
        XCTAssertEqual(empty.state.defaultSourceIDsHint, [])
        XCTAssertTrue(empty.state.requiresCurrentSourceValidation)
        XCTAssertEqual(nonempty.state.defaultSourceIDsHint, ["unverified-source"])
        XCTAssertTrue(nonempty.state.requiresCurrentSourceValidation)

        let maximumIdentifier = String(repeating: "é", count: SettingValue.maximumStringBytes / 2)
        let atMaximum = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope,
            entries: [try M09OwnerLegacySettingEntry(
                key: M09Settings.defaultSourceIDsLegacyAlias,
                value: SettingValue(stringList: [maximumIdentifier])
            )]
        )
        XCTAssertEqual(atMaximum.state.defaultSourceIDsHint, [maximumIdentifier])
        XCTAssertThrowsError(try SettingValue(stringList: [maximumIdentifier + "é"]))
        XCTAssertThrowsError(try SettingValue(stringList: ["invalid\nsource"]))
    }

    func testOwnerV1MigrationRejectsDuplicateSourceHintsInsteadOfNormalizingTheSet() throws {
        let fixture = try M09Fixture()
        let duplicateHints = try M09OwnerLegacySettingEntry(
            key: M09Settings.defaultSourceIDsLegacyAlias,
            value: SettingValue(stringList: ["source-a", "source-a"])
        )
        XCTAssertThrowsError(try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: [duplicateHints]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testMigrationRejectsUnsupportedLargeScopeProvenanceBeforeAccounting() throws {
        let fixture = try M09Fixture()
        let account = AccountID(rawValue: M09Fixture.uuid(33))
        let longTeamID = "private-team-provenance-"
            + String(repeating: "T", count: ConfigSnapshot.maximumCompatibilityBytes + 1)
        let unsupportedTeamScope = try SettingScope(
            installationID: fixture.installationID,
            accountID: account,
            teamID: AppleTeamID(rawValue: longTeamID)
        )
        let entry = try M09LegacySettingEntry(
            key: "opaque",
            value: SettingValue(boolean: false),
            sourceScopeProvenance: unsupportedTeamScope
        )

        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: [entry]
        )) { error in
            XCTAssertEqual((error as? Failure)?.classification.code, .staleGeneration)
            let rendered = "\(String(describing: error)) \(String(reflecting: error))"
            XCTAssertFalse(rendered.contains(longTeamID))
        }
    }

    func testOwnerV1MigrationRejectsDuplicateRecognizedAndUnknownKeysWithoutPartialState() throws {
        let fixture = try M09Fixture()
        let first = try M09OwnerLegacySettingEntry(
            key: M09Settings.defaultSourceIDsLegacyAlias,
            value: SettingValue(stringList: ["source-a"])
        )
        let conflicting = try M09OwnerLegacySettingEntry(
            key: M09Settings.defaultSourceIDsLegacyAlias,
            value: SettingValue(stringList: ["source-b"])
        )
        let unknown = try M09OwnerLegacySettingEntry(key: "opaque", value: SettingValue(boolean: false))
        for pair in [[first, conflicting], [first, first]] {
            XCTAssertThrowsError(try M09Settings.migrateOwnerState(
                sourceSchema: .version(1), targetScope: fixture.globalScope, entries: pair
            )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
        }
        XCTAssertThrowsError(try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope, entries: [unknown, unknown]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
        XCTAssertThrowsError(try M09Settings.migrateOwnerState(
            sourceSchema: .version(1), targetScope: fixture.globalScope,
            entries: [first, try M09OwnerLegacySettingEntry(key: "DEFAULTSOURCEIDS", value: first.value)]
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput) }
    }

    func testM09ValuesAndFailuresRedactPrivateConfigurationData() throws {
        let fixture = try M09Fixture()
        let privateTrack = "private-account-track-sentinel"
        let privateSourceID = "private-source-identifier-sentinel"
        let entry = try M09LegacySettingEntry(key: "private-unknown-key-sentinel", value: SettingValue(string:privateTrack))
        let migration = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: [entry]
        )

        let globalSnapshot = try fixture.snapshot(
            scope: fixture.globalScope,
            revision: 7,
            settings: [try fixture.setting(
                M09Settings.set079,
                SettingValue(string: privateTrack),
                scope: fixture.globalScope
            )]
        )
        let global = try M09GlobalConfiguration(
            snapshot: globalSnapshot,
            expectedScope: fixture.globalScope,
            expectedRevision: ConfigurationRevision(rawValue: 7)
        )
        let sourceSnapshot = try fixture.snapshot(
            scope: fixture.sourceScope,
            revision: 4,
            settings: [try fixture.setting(
                M09Settings.set079,
                SettingValue(string: privateTrack),
                scope: fixture.sourceScope
            )]
        )
        let source = try M09SourceOverrides(
            snapshot: sourceSnapshot,
            expectedScope: fixture.sourceScope,
            expectedRevision: ConfigurationRevision(rawValue: 4)
        )
        let resolved = try M09ResolvedSourceConfiguration(global: global, source: source)
        let ownerMigration = try M09Settings.migrateOwnerState(
            sourceSchema: .version(1),
            targetScope: fixture.globalScope,
            entries: [try M09OwnerLegacySettingEntry(
                key: M09Settings.defaultSourceIDsLegacyAlias,
                value: SettingValue(stringList: [privateSourceID])
            )]
        )
        let rendered = [
            String(describing: migration), String(reflecting: migration),
            String(describing: migration.unconsumedLegacyEntries[0]),
            String(reflecting: migration.unconsumedLegacyEntries[0]),
            String(describing: migration.unconsumedLegacyEntries[0].value),
            String(reflecting: migration.unconsumedLegacyEntries[0].value),
            String(describing: global), String(reflecting: global),
            String(describing: source), String(reflecting: source),
            String(describing: resolved), String(reflecting: resolved),
            String(describing: ownerMigration), String(reflecting: ownerMigration),
            String(describing: ownerMigration.state), String(reflecting: ownerMigration.state)
        ].joined(separator: " ")
        XCTAssertFalse(rendered.contains(privateTrack))
        XCTAssertFalse(rendered.contains(privateSourceID))
        XCTAssertFalse(rendered.contains("private-unknown-key-sentinel"))

        let malformed = try M09LegacySettingEntry(
            key: M09Settings.betaUpdatesLegacyAlias,
            value: SettingValue(string: privateTrack)
        )
        let typeFailure: Failure
        do {
            _ = try M09Settings.migrateConfiguration(
                sourceSchema: .version(SettingSchema.v1Version),
                targetScope: fixture.globalScope,
                entries: [malformed]
            )
            XCTFail("An invalid legacy value type must fail migration.")
            return
        } catch let caught as Failure {
            XCTAssertEqual(caught.classification.code, .invalidInput)
            typeFailure = caught
        } catch {
            XCTFail("Migration must report a typed Failure.")
            return
        }
        let typeErrorText = "\(String(describing: typeFailure)) \(String(reflecting: typeFailure))"
        XCTAssertFalse(typeErrorText.contains(privateTrack))
        XCTAssertFalse(typeErrorText.contains("private-unknown-key-sentinel"))

        let foreign = try M09LegacySettingEntry(
            key: "private-unknown-key-sentinel",
            value: SettingValue(string: privateTrack),
            sourceScopeProvenance: fixture.sourceScope
        )
        XCTAssertThrowsError(try M09Settings.migrateConfiguration(
            sourceSchema: .version(SettingSchema.v1Version),
            targetScope: fixture.globalScope,
            entries: [foreign]
        )) { error in
            XCTAssertEqual((error as? Failure)?.classification.code, .staleGeneration)
            let text = "\(String(describing: error)) \(String(reflecting: error))"
            XCTAssertFalse(text.contains(privateTrack))
            XCTAssertFalse(text.contains("private-unknown-key-sentinel"))
            XCTAssertFalse(text.contains(fixture.installationID.rawValue.uuidString))
        }
    }

    func testPureMigrationHasNoCancellationStorageOrCleanupSideEffects() throws {
        let fixture = try M09Fixture()
        let entry = try M09LegacySettingEntry(key: M09Settings.betaUpdatesLegacyAlias, value: SettingValue(boolean:true))
        let first = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: [entry]
        )
        let second = try M09Settings.migrateConfiguration(
            sourceSchema: .unversionedUserDefaults, targetScope: fixture.globalScope, entries: [entry]
        )
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.settings.count, 1)
        XCTAssertEqual(first.settings[0].value, SettingValue(boolean: true))
        // The migration is a pure value transformation: there is no persistence, cleanup, timer,
        // network, cancellation or mutation port to invoke at this Domain boundary.
    }
}

private struct M09Fixture {
    let installationID: InstallationID
    let globalScope: SettingScope
    let sourceScope: SettingScope
    let otherSourceScope: SettingScope
    let deviceScope: SettingScope

    init(installation: UUID? = nil) throws {
        let install = installation ?? Self.uuid(1)
        installationID = InstallationID(rawValue: install)
        globalScope = try SettingScope(installationID: installationID)
        sourceScope = try SettingScope(installationID: installationID, sourceID: SourceID(rawValue: Self.uuid(2)))
        otherSourceScope = try SettingScope(installationID: installationID, sourceID: SourceID(rawValue: Self.uuid(3)))
        deviceScope = try SettingScope(installationID: installationID, deviceID: DeviceID(rawValue: Self.uuid(4)))
    }

    func snapshot(
        scope: SettingScope,
        revision: UInt64,
        schemaVersion: UInt32 = SettingSchema.v1Version,
        settings: [ConfigurationSetting] = []
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: schemaVersion,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: scope,
            settings: settings
        )
    }

    func setting(_ rawID: String, _ value: SettingValue, scope: SettingScope) throws -> ConfigurationSetting {
        ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID(rawID), scope: scope),
            value: value,
            businessOwner: .sourcesAndCatalog
        )
    }

    func value(for descriptor: SettingDescriptor) throws -> SettingValue {
        switch descriptor.valueKind {
        case .boolean: return SettingValue(boolean: true)
        case .string:
            if descriptor.id.rawValue == M09Settings.set091 { return try SettingValue(string: "name") }
            return try SettingValue(string: "custom-track")
        default: throw M09SettingsFailureHarness.invalid()
        }
    }

    static func uuid(_ tail: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, tail))
    }
}

private actor M09ConfigurationPortStub: ConfigurationPort {
    private let snapshots: [SettingScope: ConfigSnapshot]

    init(snapshots: [SettingScope: ConfigSnapshot]) { self.snapshots = snapshots }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard let snapshot = snapshots[scope] else { throw CancellationError() }
        return snapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        throw CancellationError()
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        throw CancellationError()
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw CancellationError()
    }
}

private actor M09SnapshotGatePort: ConfigurationPort {
    private let value: ConfigSnapshot
    private var snapshotContinuation: CheckedContinuation<Void, Never>?
    private var requestContinuation: CheckedContinuation<Void, Never>?
    private var readCount = 0
    private var mutationCount = 0

    init(snapshot: ConfigSnapshot) { value = snapshot }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        let wasCancelledOnEntry = Task.isCancelled
        readCount += 1
        if !wasCancelledOnEntry {
            await withCheckedContinuation { continuation in
                snapshotContinuation = continuation
                requestContinuation?.resume()
                requestContinuation = nil
            }
        }
        return value
    }

    func snapshotReadCount() -> Int { readCount }
    func mutationAttemptCount() -> Int { mutationCount }

    func waitUntilSnapshotIsRequested() async {
        guard snapshotContinuation == nil else { return }
        await withCheckedContinuation { continuation in requestContinuation = continuation }
    }

    func releaseSnapshot() {
        snapshotContinuation?.resume()
        snapshotContinuation = nil
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        mutationCount += 1
        throw CancellationError()
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        mutationCount += 1
        throw CancellationError()
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        mutationCount += 1
        throw CancellationError()
    }
}

private actor M09InvocationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func pauseUntilReleased() async {
        await withCheckedContinuation { parked in
            continuation = parked
            waiter?.resume()
            waiter = nil
        }
    }

    func waitUntilPaused() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private enum M09SettingsFailureHarness {
    static func invalid(scope: SettingScope? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ),
            scope: scope?.identity
        )
    }
}
