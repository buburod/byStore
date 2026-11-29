import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0023Tests: XCTestCase {
    /// Independent literal oracle from the nine SET crosswalk rows and pinned view-model sources.
    /// It intentionally does not derive identities or defaults from SessionSettings.descriptors.
    private let expectedContracts: [ExpectedSessionSetting] = [
        .init(
            id: "SET-179",
            symbol: "StorageExplorer.sortOption",
            valueType: .storageSortOption,
            defaultValue: .storageSortOption(.name),
            allowedValues: .storageSortOptions,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            effect: .updateExplorerPresentation
        ),
        .init(
            id: "SET-180",
            symbol: "StorageExplorer.sortAscending",
            valueType: .boolean,
            defaultValue: .boolean(true),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            effect: .updateExplorerPresentation
        ),
        .init(
            id: "SET-181",
            symbol: "StorageExplorer.groupFoldersFirst",
            valueType: .boolean,
            defaultValue: .boolean(true),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            effect: .updateExplorerPresentation
        ),
        .init(
            id: "SET-182",
            symbol: "StorageExplorer.isTextWrapEnabled",
            valueType: .boolean,
            defaultValue: .boolean(true),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            effect: .updateExplorerPresentation
        ),
        .init(
            id: "SET-183",
            symbol: "ConsoleLog.activeSource",
            valueType: .consoleLogSource,
            defaultValue: .consoleLogSource(.console),
            allowedValues: .consoleLogSources,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            effect: .cancelDrainAndReplaceLogWatcher
        ),
        .init(
            id: "SET-184",
            symbol: "ConsoleLog.showTimestamp",
            valueType: .boolean,
            defaultValue: .boolean(false),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            effect: .updateRenderedLogPresentation
        ),
        .init(
            id: "SET-185",
            symbol: "ConsoleLog.fontSize",
            valueType: .cgFloat,
            defaultValue: .cgFloat(12),
            allowedValues: .finiteCGFloatRange(minimum: 6, maximum: 30),
            owner: .diagnostics,
            writer: .m18PresentationModel,
            effect: .updateRenderedLogPresentation
        ),
        .init(
            id: "SET-186",
            symbol: "AnisetteEditor.viewMode",
            valueType: .integer,
            defaultValue: .editorViewMode(.interactive),
            allowedValues: .editorViewModes,
            owner: .configuration,
            writer: .m02PresentationModel,
            effect: .updateEditorPresentationOnly
        ),
        .init(
            id: "SET-187",
            symbol: "SideSignEditor.viewMode",
            valueType: .integer,
            defaultValue: .editorViewMode(.interactive),
            allowedValues: .editorViewModes,
            owner: .configuration,
            writer: .m02PresentationModel,
            effect: .updateEditorPresentationOnly
        )
    ]

    func testAllNineDescriptorsMatchTheIndependentCrosswalkOracle() throws {
        let descriptors = SessionSettings.descriptors
        XCTAssertEqual(descriptors.count, 9)
        XCTAssertEqual(Set(descriptors.map { $0.id.rawValue }).count, 9)
        XCTAssertEqual(Set(descriptors.map { $0.id.rawValue }), Set(expectedContracts.map(\.id)))

        for contract in expectedContracts {
            let descriptor = try XCTUnwrap(descriptors.first { $0.id.rawValue == contract.id })
            XCTAssertEqual(descriptor.sourceSymbol, contract.symbol, contract.id)
            XCTAssertEqual(descriptor.valueType, contract.valueType, contract.id)
            XCTAssertEqual(descriptor.sourceDefault, contract.defaultValue, contract.id)
            XCTAssertEqual(descriptor.acceptedDefault, contract.defaultValue, contract.id)
            XCTAssertNil(descriptor.acceptedByStoreOverride, contract.id)
            XCTAssertEqual(descriptor.allowedValues, contract.allowedValues, contract.id)
            XCTAssertEqual(descriptor.owner, contract.owner, contract.id)
            XCTAssertEqual(descriptor.consumer, contract.owner, contract.id)
            XCTAssertEqual(descriptor.writer, contract.writer, contract.id)
            XCTAssertEqual(descriptor.scope, .owningViewModel, contract.id)
            XCTAssertEqual(descriptor.storage, .processMemoryOnly, contract.id)
            XCTAssertEqual(descriptor.migration, .none, contract.id)
            XCTAssertTrue(descriptor.historicalAliases.isEmpty, contract.id)
            XCTAssertEqual(descriptor.effect, contract.effect, contract.id)
            XCTAssertEqual(descriptor.restart, .none, contract.id)
            XCTAssertEqual(descriptor.privacy, .privateMetadata, contract.id)
            XCTAssertFalse(descriptor.isFrozenOperationInput, contract.id)
        }

        XCTAssertEqual(SessionSettingID.allCases.count, 9)
        XCTAssertEqual(Set(SessionSettingID.allCases.map(\.rawValue)), Set(expectedContracts.map(\.id)))
    }

    func testStorageExplorerDefaultsSortSelectionAndViewModelIsolation() {
        let initial = StorageExplorerSessionSettings()
        XCTAssertEqual(initial.sortOption, .name)
        XCTAssertTrue(initial.sortAscending)
        XCTAssertTrue(initial.groupFoldersFirst)
        XCTAssertTrue(initial.isTextWrapEnabled)
        XCTAssertEqual(
            Set(StorageSortOption.allCases.map(\.rawValue)),
            ["Name", "Date Modified", "Size", "Type"]
        )

        let descendingByName = initial.selectingSortOption(.name)
        XCTAssertEqual(descendingByName.sortOption, .name)
        XCTAssertFalse(descendingByName.sortAscending)
        XCTAssertTrue(initial.sortAscending, "Selecting a sort option must not mutate the prior value snapshot.")

        let ascendingBySize = descendingByName.selectingSortOption(.size)
        XCTAssertEqual(ascendingBySize.sortOption, .size)
        XCTAssertTrue(ascendingBySize.sortAscending, "A new field resets order to ascending.")

        let changedDisplay = ascendingBySize
            .settingGroupFoldersFirst(false)
            .settingTextWrap(false)
        XCTAssertFalse(changedDisplay.groupFoldersFirst)
        XCTAssertFalse(changedDisplay.isTextWrapEnabled)
        XCTAssertEqual(changedDisplay.sortOption, .size)
        XCTAssertTrue(changedDisplay.sortAscending)

        let independentViewModel = StorageExplorerSessionSettings()
        XCTAssertEqual(independentViewModel, initial)
        XCTAssertNotEqual(independentViewModel, changedDisplay)
        XCTAssertEqual(StorageExplorerSessionSettings(), StorageExplorerSessionSettings())
    }

    func testStorageSortRawValueValidationRejectsUnknownValues() throws {
        XCTAssertEqual(try StorageSortOption(validatingRawValue: "Date Modified"), .dateModified)
        XCTAssertThrowsError(try StorageSortOption(validatingRawValue: "unsupported-sort")) { error in
            let failure = error as? Failure
            XCTAssertEqual(failure?.domain, .configuration)
            XCTAssertEqual(failure?.code, .invalidInput)
        }
    }

    func testConsoleLogDefaultsSourceSelectionAndFontBounds() throws {
        let initial = ConsoleLogSessionSettings()
        XCTAssertEqual(initial.activeSource, .console)
        XCTAssertFalse(initial.showTimestamp)
        XCTAssertEqual(initial.fontSize, 12)

        let widget = initial.selectingSource(.widget)
        XCTAssertEqual(widget.activeSource, .widget)
        XCTAssertEqual(initial.activeSource, .console)
        XCTAssertEqual(initial.selectingSource(.console), initial)

        let timestamped = widget.settingShowTimestamp(true)
        XCTAssertTrue(timestamped.showTimestamp)
        XCTAssertFalse(widget.showTimestamp)
        XCTAssertEqual(ConsoleLogSessionSettings(), initial, "A replacement view-model starts from session defaults.")

        let lowerBoundary = try ConsoleLogSessionSettings(activeSource: .console, showTimestamp: false, fontSize: 6)
        let upperBoundary = try ConsoleLogSessionSettings(activeSource: .console, showTimestamp: false, fontSize: 30)
        XCTAssertEqual(lowerBoundary.decreasingFontSize().fontSize, 6)
        XCTAssertEqual(upperBoundary.increasingFontSize().fontSize, 30)
        XCTAssertEqual(
            try ConsoleLogSessionSettings(activeSource: .console, showTimestamp: false, fontSize: 7)
                .decreasingFontSize().fontSize,
            6
        )
        XCTAssertEqual(
            try ConsoleLogSessionSettings(activeSource: .console, showTimestamp: false, fontSize: 29)
                .increasingFontSize().fontSize,
            30
        )

        for invalidFontSize: CGFloat in [5.999, 30.001, .nan, .infinity] {
            XCTAssertThrowsError(
                try ConsoleLogSessionSettings(
                    activeSource: .console,
                    showTimestamp: false,
                    fontSize: invalidFontSize
                )
            ) { error in
                let failure = error as? Failure
                XCTAssertEqual(failure?.domain, .configuration)
                XCTAssertEqual(failure?.code, .invalidInput)
            }
        }
    }

    func testImportedLogRequiresAFileURLAndKeepsItOutOfDiagnosticDescriptions() throws {
        let sentinel = "PRIVATE-LOG-PATH-SESSION-0023"
        let fileURL = URL(fileURLWithPath: "/private/\(sentinel)/console.log")
        let reference = try ImportedLogFileReference(url: fileURL)
        XCTAssertEqual(reference.url, fileURL)

        let source = ConsoleLogSource.imported(url: reference)
        let settings = try ConsoleLogSessionSettings(activeSource: source, showTimestamp: false, fontSize: 12)
        for representation in [
            String(describing: reference), String(reflecting: reference),
            String(describing: source), String(reflecting: source),
            String(describing: settings), String(reflecting: settings)
        ] {
            XCTAssertFalse(representation.contains(sentinel), representation)
            XCTAssertFalse(representation.contains("/private/"), representation)
        }

        let invalidURL = URL(string: "https://example.invalid/\(sentinel)")
        let failure = try XCTUnwrap(invalidURL).withSessionReferenceFailure()
        XCTAssertEqual(failure.domain, .configuration)
        XCTAssertEqual(failure.code, .invalidInput)
        XCTAssertFalse(String(describing: failure).contains(sentinel))
        XCTAssertFalse(String(reflecting: failure).contains(sentinel))
    }

    func testEditorModesAreTypedIndependentPresentationOnlyValues() throws {
        let anisetteInitial = AnisetteEditorSessionSettings()
        let sideSignInitial = SideSignEditorSessionSettings()
        XCTAssertEqual(anisetteInitial.viewMode, .interactive)
        XCTAssertEqual(sideSignInitial.viewMode, .interactive)
        XCTAssertEqual(ConfigurationEditorViewMode.interactive.rawValue, 0)
        XCTAssertEqual(ConfigurationEditorViewMode.rawJSON.rawValue, 1)

        let anisetteRaw = try anisetteInitial.selecting(rawValue: 1)
        XCTAssertEqual(anisetteRaw.viewMode, .rawJSON)
        XCTAssertEqual(anisetteInitial.viewMode, .interactive)
        XCTAssertEqual(sideSignInitial.viewMode, .interactive, "Editor presentation state is not shared.")

        let sideSignRaw = try sideSignInitial.selecting(rawValue: 1)
        XCTAssertEqual(sideSignRaw.viewMode, .rawJSON)
        XCTAssertEqual(anisetteRaw.viewMode, sideSignRaw.viewMode)

        for invalidRawValue in [-1, 2, Int.max] {
            XCTAssertThrowsError(try ConfigurationEditorViewMode(validatingRawValue: invalidRawValue)) { error in
                let failure = error as? Failure
                XCTAssertEqual(failure?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try anisetteInitial.selecting(rawValue: 2))
        XCTAssertThrowsError(try sideSignInitial.selecting(rawValue: 2))
    }

    func testSessionIDsRemainUnconsumedBesideAnActiveM18PreferenceAcrossInputPermutations() throws {
        let durableDescriptorProviders: [[SettingDescriptor]] = [
            try M01Settings.configurationDescriptors(),
            try ProviderSettings.configurationDescriptors(),
            try M03Settings.configurationDescriptors(),
            try M05Settings.configurationDescriptors(),
            try M06Settings.configurationDescriptors(),
            try M07Settings.configurationDescriptors(),
            try M08Settings.configurationDescriptors(),
            try M09Settings.configurationDescriptors(),
            try M10Settings.configurationDescriptors(),
            try M11Settings.configurationDescriptors(),
            try M12Settings.configurationDescriptors(),
            try M13Settings.configurationDescriptors(),
            try M14Settings.configurationDescriptors(),
            try M18Settings.configurationDescriptors()
        ]
        let durableIDs = Set(durableDescriptorProviders.flatMap { $0.map { $0.id.rawValue } })
        XCTAssertTrue(Set(expectedContracts.map(\.id)).isDisjoint(with: durableIDs))

        let descriptors = durableDescriptorProviders.flatMap { $0 }
        let schema = try SettingSchema(registry: SettingDescriptorRegistry(descriptors: descriptors))
        let scope = try Self.globalScope()
        let invalidPersistedRows = try expectedContracts.map { contract in
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID(contract.id), scope: scope),
                value: try SettingValue(string: "session-only"),
                businessOwner: .diagnostics
            )
        }
        let revision = ConfigurationRevision(rawValue: 17)
        let snapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: SettingSchema.v1Version, revision: revision),
            scope: scope,
            settings: invalidPersistedRows
        )
        let before = snapshot
        let issues = schema.validateSnapshot(snapshot)
        let unknownIDs = Set(issues.filter { $0.code == .existingUnknownIdentifier }.compactMap { $0.settingID?.rawValue })
        XCTAssertEqual(unknownIDs, Set(expectedContracts.map(\.id)))
        XCTAssertEqual(snapshot, before)
        XCTAssertEqual(snapshot.revision, revision)

        let sessionEntries = try expectedContracts.flatMap { contract in
            try [contract.id, contract.symbol].map { key in
                try M18LegacySettingEntry(
                    key: key,
                    value: try Self.historicalProbeValue(for: contract.id)
                )
            }
        }
        let activeM18Alias = try M18LegacySettingEntry(
            key: "isDebugModeEnabled",
            value: SettingValue(boolean: true)
        )
        let originalEntries = sessionEntries + [activeM18Alias]
        let shuffledIndices = originalEntries.indices.sorted { left, right in
            (left * 17 + 5) % originalEntries.count < (right * 17 + 5) % originalEntries.count
        }
        let permutations = [
            originalEntries,
            Array(originalEntries.reversed()),
            shuffledIndices.map { originalEntries[$0] }
        ]
        let migrations = try permutations.map { entries in
            try M18Settings.migrateConfiguration(
                entries,
                sourceSchema: .unversionedUserDefaults,
                globalScope: scope
            )
        }
        let legacy = try XCTUnwrap(migrations.first)
        for migration in migrations.dropFirst() {
            XCTAssertEqual(migration, legacy)
            XCTAssertEqual(migration.settings, legacy.settings)
            XCTAssertEqual(migration.unconsumedLegacyEntries, legacy.unconsumedLegacyEntries)
            XCTAssertEqual(migration.migratedSettingIDs, legacy.migratedSettingIDs)
        }
        XCTAssertEqual(legacy.settings.map { $0.identity.id.rawValue }, [M18Settings.debugModeSettingID])
        XCTAssertEqual(legacy.settings.first?.value, SettingValue(boolean: true))
        let expectedUnconsumed = sessionEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
        XCTAssertEqual(legacy.unconsumedLegacyEntries, expectedUnconsumed)
        XCTAssertEqual(legacy.unconsumedLegacyKeys, expectedUnconsumed.map(\.key))
        XCTAssertEqual(legacy.migratedSettingIDs.map(\.rawValue), [M18Settings.debugModeSettingID])
        XCTAssertEqual(snapshot, before, "A legacy migration read must not mutate an active snapshot.")

        // The available Domain initialization boundary has no migration input: new owner models
        // remain at defaults even after non-default historical metadata was inspected.
        let storage = StorageExplorerSessionSettings()
        let console = ConsoleLogSessionSettings()
        let anisetteEditor = AnisetteEditorSessionSettings()
        let sideSignEditor = SideSignEditorSessionSettings()
        XCTAssertEqual(storage.sortOption, .name)
        XCTAssertTrue(storage.sortAscending)
        XCTAssertTrue(storage.groupFoldersFirst)
        XCTAssertTrue(storage.isTextWrapEnabled)
        XCTAssertEqual(console.activeSource, .console)
        XCTAssertFalse(console.showTimestamp)
        XCTAssertEqual(console.fontSize, 12)
        XCTAssertEqual(anisetteEditor.viewMode, .interactive)
        XCTAssertEqual(sideSignEditor.viewMode, .interactive)

        // A value with the wrong type is opaque because the identifier is not a registered
        // durable descriptor or migration alias. It is not coerced into session state.
        let wrongTyped = try M18LegacySettingEntry(key: "SET-180", value: SettingValue(string: "false"))
        let wrongTypedResult = try M18Settings.migrateConfiguration(
            [wrongTyped], sourceSchema: .unversionedUserDefaults, globalScope: scope
        )
        XCTAssertTrue(wrongTypedResult.settings.isEmpty)
        XCTAssertEqual(wrongTypedResult.unconsumedLegacyEntries, [wrongTyped])

        let caseVariant = try M18LegacySettingEntry(key: "set-179", value: try SettingValue(string: "Type"))
        let caseVariantResult = try M18Settings.migrateConfiguration(
            [caseVariant], sourceSchema: .unversionedUserDefaults, globalScope: scope
        )
        XCTAssertTrue(caseVariantResult.settings.isEmpty)
        XCTAssertEqual(caseVariantResult.unconsumedLegacyEntries, [caseVariant])

        let duplicate = try M18LegacySettingEntry(key: "SET-179", value: try SettingValue(string: "Size"))
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [duplicate, duplicate], sourceSchema: .unversionedUserDefaults, globalScope: scope
        )) { error in
            XCTAssertEqual((error as? Failure)?.domain, .configuration)
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
        let conflictingDuplicate = try M18LegacySettingEntry(
            key: "SET-179",
            value: try SettingValue(string: "Date Modified")
        )
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [duplicate, conflictingDuplicate],
            sourceSchema: .unversionedUserDefaults,
            globalScope: scope
        )) { error in
            XCTAssertEqual((error as? Failure)?.domain, .configuration)
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testSessionValuesRemainIndependentOfDurableSnapshotsAndOperationAuthority() throws {
        let before = StorageExplorerSessionSettings()
        let changed = before.selectingSortOption(.type).settingTextWrap(false)
        XCTAssertEqual(before, StorageExplorerSessionSettings())
        XCTAssertNotEqual(before, changed)

        let descriptors = SessionSettings.descriptors
        XCTAssertTrue(descriptors.allSatisfy { $0.storage == .processMemoryOnly })
        XCTAssertTrue(descriptors.allSatisfy { $0.migration == .none })
        XCTAssertTrue(descriptors.allSatisfy { $0.restart == .none })
        XCTAssertTrue(descriptors.allSatisfy { !$0.isFrozenOperationInput })
        XCTAssertTrue(descriptors.allSatisfy { $0.acceptedByStoreOverride == nil })
    }

    private static func globalScope() throws -> SettingScope {
        let installationUUID = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000023"))
        return try SettingScope(installationID: InstallationID(installationUUID))
    }

    private static func historicalProbeValue(for id: String) throws -> SettingValue {
        switch id {
        case "SET-179": return try SettingValue(string: "Size")
        case "SET-180", "SET-181", "SET-182": return SettingValue(boolean: false)
        // ConsoleLogSource is not representable as durable SettingValue by design. Keep an
        // arbitrary opaque marker to prove that the migration never decodes it as a session enum.
        case "SET-183": return try SettingValue(string: "opaque-session-source-sentinel")
        case "SET-184": return SettingValue(boolean: true)
        case "SET-185": return try SettingValue(decimal: 18.5)
        case "SET-186", "SET-187": return SettingValue(integer: 1)
        default: throw SessionTestFailure.invalidContract
        }
    }
}

private enum SessionTestFailure: Error {
    case invalidContract
}

private struct ExpectedSessionSetting {
    let id: String
    let symbol: String
    let valueType: SessionSettingValueType
    let defaultValue: SessionSettingDefaultValue
    let allowedValues: SessionSettingAllowedValues
    let owner: ConfigurationModule
    let writer: SessionSettingWriter
    let effect: SessionSettingEffect
}

private extension URL {
    func withSessionReferenceFailure() -> Failure {
        // The file-URL constructor rejects this value; normalize the thrown error for a direct
        // redaction assertion without retaining the raw URL or Foundation message.
        do {
            _ = try ImportedLogFileReference(url: self)
            XCTFail("A non-file URL was unexpectedly accepted.")
        } catch let failure as Failure {
            return failure
        } catch {
            XCTFail("Unexpected untyped validation error.")
        }
        return Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .invariantViolation,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            )
        )
    }
}
