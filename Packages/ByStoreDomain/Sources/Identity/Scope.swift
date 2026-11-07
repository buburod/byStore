import Foundation

public enum ApplicationScopeID: Hashable, Codable, Sendable {
    case installed(InstalledApplicationKey)
    case catalog(SourceApplicationKey)
    case portal(PortalApplicationKey)
}

public enum ScopeError: Error, Equatable, Sendable {
    case teamRequiresAccount
    case installedApplicationRequiresMatchingDevice
    case catalogApplicationRequiresMatchingSource
    case portalApplicationRequiresMatchingAccountAndTeam
}

/// The smallest identity set meaningful to one operation; team authority is never global.
public struct Scope: Hashable, Codable, Sendable {
    public let installationID: InstallationID
    public let accountID: AccountID?
    public let teamID: AppleTeamID?
    public let deviceID: DeviceID?
    public let appID: ApplicationScopeID?
    public let sourceID: SourceID?

    public init(
        installationID: InstallationID,
        accountID: AccountID? = nil,
        teamID: AppleTeamID? = nil,
        deviceID: DeviceID? = nil,
        appID: ApplicationScopeID? = nil,
        sourceID: SourceID? = nil
    ) throws {
        if teamID != nil && accountID == nil {
            throw ScopeError.teamRequiresAccount
        }

        if let appID {
            switch appID {
            case .installed(let key) where key.deviceID != deviceID:
                throw ScopeError.installedApplicationRequiresMatchingDevice
            case .catalog(let key) where key.sourceID != sourceID:
                throw ScopeError.catalogApplicationRequiresMatchingSource
            case .portal(let key):
                guard key.accountTeam.accountID == accountID,
                      key.accountTeam.appleTeamID == teamID else {
                    throw ScopeError.portalApplicationRequiresMatchingAccountAndTeam
                }
            default:
                break
            }
        }

        self.installationID = installationID
        self.accountID = accountID
        self.teamID = teamID
        self.deviceID = deviceID
        self.appID = appID
        self.sourceID = sourceID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let installationID = try container.decode(InstallationID.self, forKey: .installationID)
        let accountID = try container.decodeIfPresent(AccountID.self, forKey: .accountID)
        let teamID = try container.decodeIfPresent(AppleTeamID.self, forKey: .teamID)
        let deviceID = try container.decodeIfPresent(DeviceID.self, forKey: .deviceID)
        let appID = try container.decodeIfPresent(ApplicationScopeID.self, forKey: .appID)
        let sourceID = try container.decodeIfPresent(SourceID.self, forKey: .sourceID)

        do {
            try self.init(
                installationID: installationID,
                accountID: accountID,
                teamID: teamID,
                deviceID: deviceID,
                appID: appID,
                sourceID: sourceID
            )
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .appID,
                in: container,
                debugDescription: "The scope contains incompatible identity references."
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case installationID
        case accountID
        case teamID
        case deviceID
        case appID
        case sourceID
    }
}

