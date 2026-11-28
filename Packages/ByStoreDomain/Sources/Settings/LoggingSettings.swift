import Foundation

/// Pinned SideStore operation-step names used by the SET-139...SET-178 compatibility leaves.
/// The unknown step is a generic fallback bucket, not a declaration of a concrete operation.
public enum M18OperationLoggingStep: String, CaseIterable, Codable, Hashable, Sendable {
    case backupAppData
    case cacheApp
    case cleanStagedApp
    case deactivateApp
    case downloadApp
    case exportResignedIPA
    case fetchProvisioningProfiles
    case installApp
    case markAppInactive
    case stageBackupApp
    case changeAppIcon
    case prepareAppExtensionBundleIDs
    case preflightChecks
    case refreshApp
    case removeApp
    case removeBackupData
    case removeAppExtensions
    case resignApp
    case restoreAppData
    case sendApp
    case stageApp
    case uninstallApp
    case userCustomization
    case verifyApp
    case verifyCertificate
    case updateAppCertificate
    case embedSigningCert
    case cacheSigningCert
    case cacheResignedMetadata
    case patchInfoPlist
    case createIPA
    case signIn
    case backgroundRefreshApps
    case clearAppCache
    case enableJIT
    case syncAppIDs
    case fetchSource
    case scheduleExpirationWarningNotification
    case injectBatchProfiles
    case unknown
}

/// Immutable M18-facing operation logging preferences from one committed global snapshot.
/// These preferences control diagnostic detail only. They never relax the required redaction
/// policy or create a logging sink.
public struct M18OperationLoggingConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let masterSwitchEnabled: Bool
    public let enabledSteps: Set<M18OperationLoggingStep>

    public func isOperationLoggingEnabled(for step: M18OperationLoggingStep) -> Bool {
        masterSwitchEnabled && enabledSteps.contains(step)
    }

    public var description: String { "M18OperationLoggingConfiguration(<redacted>)" }
    public var debugDescription: String { description }

    init(masterSwitchEnabled: Bool, enabledSteps: Set<M18OperationLoggingStep>) {
        self.masterSwitchEnabled = masterSwitchEnabled
        self.enabledSteps = enabledSteps
    }
}

/// The M02-owned CFG-v1 descriptors for per-operation diagnostic preferences.
/// All entries are installation-global Boolean preferences with an upstream false default.
/// The existing SET-053 master switch gates their effective use in M18.
public enum LoggingSettings {
    public static let firstSettingNumber = 139
    public static let settingCount = 40

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        try stepSettingPairs.map { step, settingNumber in
            try SettingDescriptor(
                id: SettingID("SET-\(settingNumber)"),
                valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)),
                allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
                aliases: ["Step_\(step.rawValue)"],
                businessOwner: .diagnostics,
                writer: .configuration,
                scopes: [.global],
                migration: .explicitAliasMapping,
                effect: .applyLive,
                transition: .none
            )
        }
    }

    static var stepSettingPairs: [(M18OperationLoggingStep, Int)] {
        // SET identifiers are persisted. Keep this explicit association independent of enum
        // declaration order so adding or moving a case cannot silently reinterpret stored data.
        [
            (.backupAppData, 139),
            (.cacheApp, 140),
            (.cleanStagedApp, 141),
            (.deactivateApp, 142),
            (.downloadApp, 143),
            (.exportResignedIPA, 144),
            (.fetchProvisioningProfiles, 145),
            (.installApp, 146),
            (.markAppInactive, 147),
            (.stageBackupApp, 148),
            (.changeAppIcon, 149),
            (.prepareAppExtensionBundleIDs, 150),
            (.preflightChecks, 151),
            (.refreshApp, 152),
            (.removeApp, 153),
            (.removeBackupData, 154),
            (.removeAppExtensions, 155),
            (.resignApp, 156),
            (.restoreAppData, 157),
            (.sendApp, 158),
            (.stageApp, 159),
            (.uninstallApp, 160),
            (.userCustomization, 161),
            (.verifyApp, 162),
            (.verifyCertificate, 163),
            (.updateAppCertificate, 164),
            (.embedSigningCert, 165),
            (.cacheSigningCert, 166),
            (.cacheResignedMetadata, 167),
            (.patchInfoPlist, 168),
            (.createIPA, 169),
            (.signIn, 170),
            (.backgroundRefreshApps, 171),
            (.clearAppCache, 172),
            (.enableJIT, 173),
            (.syncAppIDs, 174),
            (.fetchSource, 175),
            (.scheduleExpirationWarningNotification, 176),
            (.injectBatchProfiles, 177),
            (.unknown, 178)
        ]
    }
}
