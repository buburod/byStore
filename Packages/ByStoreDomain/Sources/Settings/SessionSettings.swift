import Foundation

private enum SessionSettingsContractFailure {
    static func invalidInput() -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            )
        )
    }
}

/// Stable identities for the nine view-model settings allocated to BST-CFG-0023.
/// They are not durable `SettingID` entries and are never generated from case order.
public enum SessionSettingID: String, CaseIterable, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case storageExplorerSortOption = "SET-179"
    case storageExplorerSortAscending = "SET-180"
    case storageExplorerGroupFoldersFirst = "SET-181"
    case storageExplorerTextWrap = "SET-182"
    case consoleLogActiveSource = "SET-183"
    case consoleLogShowTimestamp = "SET-184"
    case consoleLogFontSize = "SET-185"
    case anisetteEditorViewMode = "SET-186"
    case sideSignEditorViewMode = "SET-187"

    public var description: String { rawValue }
    public var debugDescription: String { description }
}

/// Exact display sort values observed in the pinned Storage Explorer source.
public enum StorageSortOption: String, CaseIterable, Hashable, Sendable {
    case name = "Name"
    case dateModified = "Date Modified"
    case size = "Size"
    case type = "Type"

    public init(validatingRawValue rawValue: String) throws {
        guard let value = Self(rawValue: rawValue) else {
            throw SessionSettingsContractFailure.invalidInput()
        }
        self = value
    }
}

/// A selected file URL, not an authorization grant or an open-file handle.
/// The M18 platform adapter must acquire security-scoped access before reading and retain it
/// until its watcher has been cancelled and drained. Domain code never opens or traverses it.
public struct ImportedLogFileReference: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    private let storedURL: URL

    public var url: URL { storedURL }

    public init(url: URL) throws {
        guard url.isFileURL else {
            throw SessionSettingsContractFailure.invalidInput()
        }
        storedURL = url
    }

    public var description: String { "ImportedLogFileReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// The console viewer's active source. Imported URLs remain in the owning view-model lifetime;
/// changing source requires the M18 adapter to cancel and drain the old watcher before releasing
/// its security scope and starting a replacement watcher.
public enum ConsoleLogSource: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case console
    case widget
    case imported(url: ImportedLogFileReference)

    public var description: String {
        switch self {
        case .console: "ConsoleLogSource.console"
        case .widget: "ConsoleLogSource.widget"
        case .imported: "ConsoleLogSource.imported(<redacted>)"
        }
    }

    public var debugDescription: String { description }
}

/// Typed replacement for the source's 0/1 editor presentation picker.
/// Switching modes changes presentation only; it does not save, import or reset configuration.
public enum ConfigurationEditorViewMode: Int, CaseIterable, Hashable, Sendable {
    case interactive = 0
    case rawJSON = 1

    public init(validatingRawValue rawValue: Int) throws {
        guard let value = Self(rawValue: rawValue) else {
            throw SessionSettingsContractFailure.invalidInput()
        }
        self = value
    }
}

public enum SessionSettingValueType: String, Hashable, Sendable {
    case storageSortOption
    case boolean
    case consoleLogSource
    case cgFloat
    case integer
}

public enum SessionSettingDefaultValue: Hashable, Sendable {
    case storageSortOption(StorageSortOption)
    case boolean(Bool)
    case consoleLogSource(ConsoleLogSource)
    case cgFloat(CGFloat)
    case editorViewMode(ConfigurationEditorViewMode)
}

public enum SessionSettingAllowedValues: Hashable, Sendable {
    case storageSortOptions
    case boolean
    case consoleLogSources
    case finiteCGFloatRange(minimum: CGFloat, maximum: CGFloat)
    case editorViewModes
}

public enum SessionSettingLifetime: String, Hashable, Sendable {
    /// The value is owned by one feature view-model and is discarded with that model.
    case owningViewModel
}

public enum SessionSettingStorage: String, Hashable, Sendable {
    case processMemoryOnly
}

public enum SessionSettingMigrationPolicy: String, Hashable, Sendable {
    case none
}

public enum SessionSettingEffect: String, Hashable, Sendable {
    case updateExplorerPresentation
    case cancelDrainAndReplaceLogWatcher
    case updateRenderedLogPresentation
    case updateEditorPresentationOnly
}

public enum SessionSettingRestartPolicy: String, Hashable, Sendable {
    case none
}

public enum SessionSettingPrivacy: String, Hashable, Sendable {
    case privateMetadata
}

public enum SessionSettingWriter: String, Hashable, Sendable {
    case m18PresentationModel
    case m02PresentationModel
}

/// Session-only schema metadata. It deliberately is not a `SettingDescriptor`, has no
/// `Codable` conformance and cannot be registered with the durable CFG-v1 writer.
public struct SessionSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SessionSettingID
    public let sourceSymbol: String
    public let valueType: SessionSettingValueType
    public let sourceDefault: SessionSettingDefaultValue
    public let acceptedDefault: SessionSettingDefaultValue
    public let acceptedByStoreOverride: SessionSettingDefaultValue?
    public let allowedValues: SessionSettingAllowedValues
    public let owner: ConfigurationModule
    public let writer: SessionSettingWriter
    public let consumer: ConfigurationModule
    public let scope: SessionSettingLifetime
    public let storage: SessionSettingStorage
    public let migration: SessionSettingMigrationPolicy
    public let historicalAliases: [String]
    public let effect: SessionSettingEffect
    public let restart: SessionSettingRestartPolicy
    public let privacy: SessionSettingPrivacy
    public let isFrozenOperationInput: Bool

    fileprivate init(
        id: SessionSettingID,
        sourceSymbol: String,
        valueType: SessionSettingValueType,
        sourceDefault: SessionSettingDefaultValue,
        allowedValues: SessionSettingAllowedValues,
        owner: ConfigurationModule,
        writer: SessionSettingWriter,
        consumer: ConfigurationModule,
        effect: SessionSettingEffect
    ) {
        self.id = id
        self.sourceSymbol = sourceSymbol
        self.valueType = valueType
        self.sourceDefault = sourceDefault
        acceptedDefault = sourceDefault
        acceptedByStoreOverride = nil
        self.allowedValues = allowedValues
        self.owner = owner
        self.writer = writer
        self.consumer = consumer
        scope = .owningViewModel
        storage = .processMemoryOnly
        migration = .none
        historicalAliases = []
        self.effect = effect
        restart = .none
        privacy = .privateMetadata
        isFrozenOperationInput = false
    }

    public var description: String { "SessionSettingDescriptor(\(id.rawValue), <redacted>)" }
    public var debugDescription: String { description }
}

/// Literal, owner-specific contract inventory for session display values. This is not an M02
/// registry: durable snapshots, migrations, ChangePlans and persistence are intentionally absent.
public enum SessionSettings {
    public static let descriptors: [SessionSettingDescriptor] = [
        SessionSettingDescriptor(
            id: .storageExplorerSortOption,
            sourceSymbol: "StorageExplorer.sortOption",
            valueType: .storageSortOption,
            sourceDefault: .storageSortOption(.name),
            allowedValues: .storageSortOptions,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            consumer: .diagnostics,
            effect: .updateExplorerPresentation
        ),
        SessionSettingDescriptor(
            id: .storageExplorerSortAscending,
            sourceSymbol: "StorageExplorer.sortAscending",
            valueType: .boolean,
            sourceDefault: .boolean(true),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            consumer: .diagnostics,
            effect: .updateExplorerPresentation
        ),
        SessionSettingDescriptor(
            id: .storageExplorerGroupFoldersFirst,
            sourceSymbol: "StorageExplorer.groupFoldersFirst",
            valueType: .boolean,
            sourceDefault: .boolean(true),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            consumer: .diagnostics,
            effect: .updateExplorerPresentation
        ),
        SessionSettingDescriptor(
            id: .storageExplorerTextWrap,
            sourceSymbol: "StorageExplorer.isTextWrapEnabled",
            valueType: .boolean,
            sourceDefault: .boolean(true),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            consumer: .diagnostics,
            effect: .updateExplorerPresentation
        ),
        SessionSettingDescriptor(
            id: .consoleLogActiveSource,
            sourceSymbol: "ConsoleLog.activeSource",
            valueType: .consoleLogSource,
            sourceDefault: .consoleLogSource(.console),
            allowedValues: .consoleLogSources,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            consumer: .diagnostics,
            effect: .cancelDrainAndReplaceLogWatcher
        ),
        SessionSettingDescriptor(
            id: .consoleLogShowTimestamp,
            sourceSymbol: "ConsoleLog.showTimestamp",
            valueType: .boolean,
            sourceDefault: .boolean(false),
            allowedValues: .boolean,
            owner: .diagnostics,
            writer: .m18PresentationModel,
            consumer: .diagnostics,
            effect: .updateRenderedLogPresentation
        ),
        SessionSettingDescriptor(
            id: .consoleLogFontSize,
            sourceSymbol: "ConsoleLog.fontSize",
            valueType: .cgFloat,
            sourceDefault: .cgFloat(12),
            allowedValues: .finiteCGFloatRange(minimum: 6, maximum: 30),
            owner: .diagnostics,
            writer: .m18PresentationModel,
            consumer: .diagnostics,
            effect: .updateRenderedLogPresentation
        ),
        SessionSettingDescriptor(
            id: .anisetteEditorViewMode,
            sourceSymbol: "AnisetteEditor.viewMode",
            valueType: .integer,
            sourceDefault: .editorViewMode(.interactive),
            allowedValues: .editorViewModes,
            owner: .configuration,
            writer: .m02PresentationModel,
            consumer: .configuration,
            effect: .updateEditorPresentationOnly
        ),
        SessionSettingDescriptor(
            id: .sideSignEditorViewMode,
            sourceSymbol: "SideSignEditor.viewMode",
            valueType: .integer,
            sourceDefault: .editorViewMode(.interactive),
            allowedValues: .editorViewModes,
            owner: .configuration,
            writer: .m02PresentationModel,
            consumer: .configuration,
            effect: .updateEditorPresentationOnly
        )
    ]

    public static func descriptor(for id: SessionSettingID) -> SessionSettingDescriptor? {
        descriptors.first { $0.id == id }
    }
}

/// Immutable state owned by one Storage Explorer view-model. Selecting the already active sort
/// field toggles direction; selecting a different field resets direction to ascending.
public struct StorageExplorerSessionSettings: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let sortOption: StorageSortOption
    public let sortAscending: Bool
    public let groupFoldersFirst: Bool
    public let isTextWrapEnabled: Bool

    public init(
        sortOption: StorageSortOption = .name,
        sortAscending: Bool = true,
        groupFoldersFirst: Bool = true,
        isTextWrapEnabled: Bool = true
    ) {
        self.sortOption = sortOption
        self.sortAscending = sortAscending
        self.groupFoldersFirst = groupFoldersFirst
        self.isTextWrapEnabled = isTextWrapEnabled
    }

    public func selectingSortOption(_ option: StorageSortOption) -> Self {
        Self(
            sortOption: option,
            sortAscending: option == sortOption ? !sortAscending : true,
            groupFoldersFirst: groupFoldersFirst,
            isTextWrapEnabled: isTextWrapEnabled
        )
    }

    public func settingGroupFoldersFirst(_ enabled: Bool) -> Self {
        Self(
            sortOption: sortOption,
            sortAscending: sortAscending,
            groupFoldersFirst: enabled,
            isTextWrapEnabled: isTextWrapEnabled
        )
    }

    public func settingTextWrap(_ enabled: Bool) -> Self {
        Self(
            sortOption: sortOption,
            sortAscending: sortAscending,
            groupFoldersFirst: groupFoldersFirst,
            isTextWrapEnabled: enabled
        )
    }

    public var description: String { "StorageExplorerSessionSettings(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable console-log presentation state owned by one console-log view-model. This value
/// defines the consumer contract only; it does not start file access or run a log watcher.
public struct ConsoleLogSessionSettings: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let minimumFontSize: CGFloat = 6
    public static let maximumFontSize: CGFloat = 30

    public let activeSource: ConsoleLogSource
    public let showTimestamp: Bool
    public let fontSize: CGFloat

    public init() {
        activeSource = .console
        showTimestamp = false
        fontSize = 12
    }

    public init(
        activeSource: ConsoleLogSource,
        showTimestamp: Bool,
        fontSize: CGFloat
    ) throws {
        guard fontSize.isFinite,
              (Self.minimumFontSize...Self.maximumFontSize).contains(fontSize) else {
            throw SessionSettingsContractFailure.invalidInput()
        }
        self.activeSource = activeSource
        self.showTimestamp = showTimestamp
        self.fontSize = fontSize
    }

    private init(validatedSource: ConsoleLogSource, showTimestamp: Bool, fontSize: CGFloat) {
        activeSource = validatedSource
        self.showTimestamp = showTimestamp
        self.fontSize = fontSize
    }

    public func selectingSource(_ source: ConsoleLogSource) -> Self {
        Self(validatedSource: source, showTimestamp: showTimestamp, fontSize: fontSize)
    }

    public func settingShowTimestamp(_ enabled: Bool) -> Self {
        Self(validatedSource: activeSource, showTimestamp: enabled, fontSize: fontSize)
    }

    public func decreasingFontSize() -> Self {
        Self(
            validatedSource: activeSource,
            showTimestamp: showTimestamp,
            fontSize: max(Self.minimumFontSize, fontSize - 1)
        )
    }

    public func increasingFontSize() -> Self {
        Self(
            validatedSource: activeSource,
            showTimestamp: showTimestamp,
            fontSize: min(Self.maximumFontSize, fontSize + 1)
        )
    }

    public var description: String { "ConsoleLogSessionSettings(<redacted>)" }
    public var debugDescription: String { description }
}

/// Per-view-model presentation mode for the Anisette configuration editor. The underlying
/// Anisette settings remain governed by their own M02 contract and change only through save,
/// import or reset operations.
public struct AnisetteEditorSessionSettings: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let viewMode: ConfigurationEditorViewMode

    public init(viewMode: ConfigurationEditorViewMode = .interactive) {
        self.viewMode = viewMode
    }

    public func selecting(rawValue: Int) throws -> Self {
        Self(viewMode: try ConfigurationEditorViewMode(validatingRawValue: rawValue))
    }

    public var description: String { "AnisetteEditorSessionSettings(<redacted>)" }
    public var debugDescription: String { description }
}

/// Per-view-model presentation mode for the SideSign configuration editor. The mode does not
/// alter SideSign headers or authenticate a Developer Portal session.
public struct SideSignEditorSessionSettings: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let viewMode: ConfigurationEditorViewMode

    public init(viewMode: ConfigurationEditorViewMode = .interactive) {
        self.viewMode = viewMode
    }

    public func selecting(rawValue: Int) throws -> Self {
        Self(viewMode: try ConfigurationEditorViewMode(validatingRawValue: rawValue))
    }

    public var description: String { "SideSignEditorSessionSettings(<redacted>)" }
    public var debugDescription: String { description }
}
