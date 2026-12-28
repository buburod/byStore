import Foundation

/// A UUID whose tag makes it impossible to substitute one entity's identity for another.
public struct InternalUUID<Tag: Sendable>: Hashable, Codable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: UUID) {
        self.init(rawValue: rawValue)
    }
}

public enum InternalIdentityTag {
    public enum Installation: Sendable {}
    public enum Account: Sendable {}
    public enum TeamMembership: Sendable {}
    public enum Session: Sendable {}
    public enum ProviderState: Sendable {}
    public enum Device: Sendable {}
    public enum PairingRecord: Sendable {}
    public enum Key: Sendable {}
    public enum SigningIdentity: Sendable {}
    public enum PortalApplicationRecord: Sendable {}
    public enum Source: Sendable {}
    public enum SourceApplication: Sendable {}
    public enum Release: Sendable {}
    public enum InstalledApplication: Sendable {}
    public enum Download: Sendable {}
    public enum SigningArtifactRecord: Sendable {}
    public enum Operation: Sendable {}
    public enum Attempt: Sendable {}
    public enum Request: Sendable {}
    public enum BackupRecord: Sendable {}
    public enum JITSession: Sendable {}
    public enum Trigger: Sendable {}
    public enum BudgetLease: Sendable {}
    public enum Decision: Sendable {}
    public enum Effect: Sendable {}
    public enum Observation: Sendable {}
}

public typealias InstallationID = InternalUUID<InternalIdentityTag.Installation>
public typealias AccountID = InternalUUID<InternalIdentityTag.Account>
public typealias TeamMembershipID = InternalUUID<InternalIdentityTag.TeamMembership>
public typealias SessionID = InternalUUID<InternalIdentityTag.Session>
public typealias ProviderStateID = InternalUUID<InternalIdentityTag.ProviderState>
public typealias DeviceID = InternalUUID<InternalIdentityTag.Device>
public typealias PairingRecordID = InternalUUID<InternalIdentityTag.PairingRecord>
public typealias KeyID = InternalUUID<InternalIdentityTag.Key>
public typealias IdentityID = InternalUUID<InternalIdentityTag.SigningIdentity>
public typealias PortalAppIDRecordID = InternalUUID<InternalIdentityTag.PortalApplicationRecord>
public typealias SourceID = InternalUUID<InternalIdentityTag.Source>
public typealias SourceAppID = InternalUUID<InternalIdentityTag.SourceApplication>
public typealias ReleaseID = InternalUUID<InternalIdentityTag.Release>
public typealias InstalledAppID = InternalUUID<InternalIdentityTag.InstalledApplication>
public typealias DownloadID = InternalUUID<InternalIdentityTag.Download>
public typealias SigningArtifactRecordID = InternalUUID<InternalIdentityTag.SigningArtifactRecord>
public typealias OperationID = InternalUUID<InternalIdentityTag.Operation>
public typealias AttemptID = InternalUUID<InternalIdentityTag.Attempt>
public typealias RequestID = InternalUUID<InternalIdentityTag.Request>
public typealias BackupRecordID = InternalUUID<InternalIdentityTag.BackupRecord>
public typealias JITSessionID = InternalUUID<InternalIdentityTag.JITSession>
public typealias TriggerID = InternalUUID<InternalIdentityTag.Trigger>
public typealias BudgetLeaseID = InternalUUID<InternalIdentityTag.BudgetLease>
public typealias DecisionID = InternalUUID<InternalIdentityTag.Decision>
public typealias EffectID = InternalUUID<InternalIdentityTag.Effect>
public typealias ObservationID = InternalUUID<InternalIdentityTag.Observation>

/// An exact external identifier. Validation and normalization belong to its owning boundary.
public struct ExternalIdentifier<Tag: Sendable>: Hashable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.init(rawValue: rawValue)
    }
}

public enum ExternalIdentifierTag {
    public enum AppleRealm: Sendable {}
    public enum AppleDSID: Sendable {}
    public enum AppleTeam: Sendable {}
    public enum AppleResource: Sendable {}
    public enum OriginalBundle: Sendable {}
    public enum EffectiveBundle: Sendable {}
    public enum NormalizedSourceURL: Sendable {}
    public enum ReleaseTrack: Sendable {}
    public enum ReleaseVersion: Sendable {}
    public enum ReleaseBuild: Sendable {}
    public enum ReleasePlatform: Sendable {}
    public enum ArtifactKind: Sendable {}
    public enum NotificationKind: Sendable {}
    public enum Provider: Sendable {}
    public enum DeviceService: Sendable {}
    public enum AccountTeamResource: Sendable {}
}

public typealias AppleRealmID = ExternalIdentifier<ExternalIdentifierTag.AppleRealm>
public typealias AppleDSID = ExternalIdentifier<ExternalIdentifierTag.AppleDSID>
public typealias AppleTeamID = ExternalIdentifier<ExternalIdentifierTag.AppleTeam>
public typealias AppleResourceID = ExternalIdentifier<ExternalIdentifierTag.AppleResource>
public typealias OriginalBundleID = ExternalIdentifier<ExternalIdentifierTag.OriginalBundle>
public typealias EffectiveBundleID = ExternalIdentifier<ExternalIdentifierTag.EffectiveBundle>
public typealias NormalizedSourceURL = ExternalIdentifier<ExternalIdentifierTag.NormalizedSourceURL>
public typealias ReleaseTrackID = ExternalIdentifier<ExternalIdentifierTag.ReleaseTrack>
public typealias ReleaseVersion = ExternalIdentifier<ExternalIdentifierTag.ReleaseVersion>
public typealias ReleaseBuild = ExternalIdentifier<ExternalIdentifierTag.ReleaseBuild>
public typealias ReleasePlatformID = ExternalIdentifier<ExternalIdentifierTag.ReleasePlatform>
public typealias ArtifactKindID = ExternalIdentifier<ExternalIdentifierTag.ArtifactKind>
public typealias NotificationKindID = ExternalIdentifier<ExternalIdentifierTag.NotificationKind>
public typealias ProviderID = ExternalIdentifier<ExternalIdentifierTag.Provider>
public typealias DeviceServiceID = ExternalIdentifier<ExternalIdentifierTag.DeviceService>
public typealias AccountTeamResourceID = ExternalIdentifier<ExternalIdentifierTag.AccountTeamResource>

/// The 32-byte result of SHA-256. This value represents a digest; it does not compute one.
public struct SHA256Digest: Hashable, Codable, Sendable {
    private static let hexadecimalDigits = Array("0123456789abcdef".utf8)

    public let bytes: Data

    public init(bytes: Data) throws {
        guard bytes.count == 32 else {
            throw DigestValidationError.invalidLength
        }
        self.bytes = bytes
    }

    public init(hex: String) throws {
        let encoded = Array(hex.utf8)
        guard encoded.count == 64 else {
            throw DigestValidationError.invalidHex
        }

        var decoded: [UInt8] = []
        decoded.reserveCapacity(32)
        for index in stride(from: 0, to: encoded.count, by: 2) {
            guard let high = Self.nibble(encoded[index]), let low = Self.nibble(encoded[index + 1]) else {
                throw DigestValidationError.invalidHex
            }
            decoded.append((high << 4) | low)
        }
        try self.init(bytes: Data(decoded))
    }

    public var hex: String {
        var result: [UInt8] = []
        result.reserveCapacity(64)
        for byte in bytes {
            result.append(Self.hexadecimalDigits[Int(byte >> 4)])
            result.append(Self.hexadecimalDigits[Int(byte & 0x0f)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let encoded = try container.decode(String.self)
        do {
            try self.init(hex: encoded)
        } catch {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected a 64-character SHA-256 hexadecimal digest."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}

public enum DigestValidationError: Error, Equatable, Sendable {
    case invalidLength
    case invalidHex
}

public struct TypedDigest<Tag: Sendable>: Hashable, Codable, Sendable {
    public let digest: SHA256Digest

    public init(digest: SHA256Digest) {
        self.digest = digest
    }
}

public enum DigestIdentityTag {
    public enum Certificate: Sendable {}
    public enum Profile: Sendable {}
    public enum Manifest: Sendable {}
    public enum PairingRecordContent: Sendable {}
    public enum CertificateFingerprint: Sendable {}
    public enum PublicKeyFingerprint: Sendable {}
    public enum ArtifactDescriptor: Sendable {}
    public enum ArtifactContent: Sendable {}
    public enum SigningArtifactContent: Sendable {}
    public enum DownloadRequestFingerprint: Sendable {}
    public enum BackupManifest: Sendable {}
    public enum ArtifactPlan: Sendable {}
    public enum ProfilePlan: Sendable {}
    public enum IdentityPlan: Sendable {}
}

public typealias CertificateID = TypedDigest<DigestIdentityTag.Certificate>
public typealias ProfileID = TypedDigest<DigestIdentityTag.Profile>
public typealias ManifestID = TypedDigest<DigestIdentityTag.Manifest>
public typealias PairingRecordContentDigest = TypedDigest<DigestIdentityTag.PairingRecordContent>
public typealias CertificateFingerprint = TypedDigest<DigestIdentityTag.CertificateFingerprint>
public typealias PublicKeyFingerprint = TypedDigest<DigestIdentityTag.PublicKeyFingerprint>
public typealias ArtifactDescriptorDigest = TypedDigest<DigestIdentityTag.ArtifactDescriptor>
public typealias ArtifactContentDigest = TypedDigest<DigestIdentityTag.ArtifactContent>
public typealias SigningArtifactContentDigest = TypedDigest<DigestIdentityTag.SigningArtifactContent>
public typealias DownloadRequestFingerprint = TypedDigest<DigestIdentityTag.DownloadRequestFingerprint>
public typealias BackupManifestDigest = TypedDigest<DigestIdentityTag.BackupManifest>
public typealias ArtifactPlanDigest = TypedDigest<DigestIdentityTag.ArtifactPlan>
public typealias ProfilePlanDigest = TypedDigest<DigestIdentityTag.ProfilePlan>
public typealias IdentityPlanDigest = TypedDigest<DigestIdentityTag.IdentityPlan>

public struct ArtifactID: Hashable, Codable, Sendable {
    public let digest: ArtifactContentDigest
    public let kind: ArtifactKindID

    public init(digest: ArtifactContentDigest, kind: ArtifactKindID) {
        self.digest = digest
        self.kind = kind
    }
}

public struct PairingRecordIdentity: Hashable, Codable, Sendable {
    public let recordID: PairingRecordID
    public let contentDigest: PairingRecordContentDigest

    public init(recordID: PairingRecordID, contentDigest: PairingRecordContentDigest) {
        self.recordID = recordID
        self.contentDigest = contentDigest
    }
}

public struct SigningArtifactID: Hashable, Codable, Sendable {
    public let recordID: SigningArtifactRecordID
    public let contentDigest: SigningArtifactContentDigest

    public init(recordID: SigningArtifactRecordID, contentDigest: SigningArtifactContentDigest) {
        self.recordID = recordID
        self.contentDigest = contentDigest
    }
}

public struct DownloadIdentity: Hashable, Codable, Sendable {
    public let downloadID: DownloadID
    public let requestFingerprint: DownloadRequestFingerprint

    public init(downloadID: DownloadID, requestFingerprint: DownloadRequestFingerprint) {
        self.downloadID = downloadID
        self.requestFingerprint = requestFingerprint
    }
}

public struct OperationIdentity: Hashable, Codable, Sendable {
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let parentOperationID: OperationID?
    public let requestID: RequestID?

    public init(
        operationID: OperationID,
        attemptID: AttemptID,
        parentOperationID: OperationID? = nil,
        requestID: RequestID? = nil
    ) {
        self.operationID = operationID
        self.attemptID = attemptID
        self.parentOperationID = parentOperationID
        self.requestID = requestID
    }
}

public struct BackupID: Hashable, Codable, Sendable {
    public let recordID: BackupRecordID
    public let manifestDigest: BackupManifestDigest

    public init(recordID: BackupRecordID, manifestDigest: BackupManifestDigest) {
        self.recordID = recordID
        self.manifestDigest = manifestDigest
    }
}

public struct AccountIdentityKey: Hashable, Codable, Sendable {
    public let realmID: AppleRealmID
    public let dsid: AppleDSID

    public init(realmID: AppleRealmID, dsid: AppleDSID) {
        self.realmID = realmID
        self.dsid = dsid
    }
}

public struct AuthenticationSessionIdentity: Hashable, Codable, Sendable {
    public let sessionID: SessionID
    public let accountID: AccountID
    public let generation: SessionGeneration

    public init(sessionID: SessionID, accountID: AccountID, generation: SessionGeneration) {
        self.sessionID = sessionID
        self.accountID = accountID
        self.generation = generation
    }
}

public enum ProviderStateOwner: Hashable, Codable, Sendable {
    case account(AccountID)
    case loginAttempt(AttemptID)
}

public struct ProviderStateKey: Hashable, Codable, Sendable {
    public let installationID: InstallationID
    public let owner: ProviderStateOwner
    public let providerID: ProviderID
    public let configurationRevision: ProviderConfigurationRevision

    public init(
        installationID: InstallationID,
        owner: ProviderStateOwner,
        providerID: ProviderID,
        configurationRevision: ProviderConfigurationRevision
    ) {
        self.installationID = installationID
        self.owner = owner
        self.providerID = providerID
        self.configurationRevision = configurationRevision
    }
}

/// Team authorization is always scoped to the account that owns the session.
public struct AccountTeamKey: Hashable, Codable, Sendable {
    public let accountID: AccountID
    public let appleTeamID: AppleTeamID

    public init(accountID: AccountID, appleTeamID: AppleTeamID) {
        self.accountID = accountID
        self.appleTeamID = appleTeamID
    }
}

/// Closed kinds for remote resources owned by one Apple developer team. The identity remains
/// scoped to the owning account because the same Apple team can be authorized through multiple
/// accounts.
public enum AccountTeamResourceKind: String, CaseIterable, Codable, Hashable, Sendable {
    case device
    case appID
    case appGroup
    case association
    case certificate
    case profile
}

/// Stable external key for a team-owned resource. `resourceID` may be the provider's exact ID or
/// a canonical natural key used before creation; it is never a global authority by itself.
public struct AccountTeamResourceKey: Hashable, Codable, Sendable {
    public let accountTeam: AccountTeamKey
    public let kind: AccountTeamResourceKind
    public let resourceID: AccountTeamResourceID

    public init(
        accountTeam: AccountTeamKey,
        kind: AccountTeamResourceKind,
        resourceID: AccountTeamResourceID
    ) {
        self.accountTeam = accountTeam
        self.kind = kind
        self.resourceID = resourceID
    }
}

public struct TeamMembershipKey: Hashable, Codable, Sendable {
    public let accountTeam: AccountTeamKey

    public init(accountTeam: AccountTeamKey) {
        self.accountTeam = accountTeam
    }
}

public struct SourceIdentityKey: Hashable, Codable, Sendable {
    public let installationID: InstallationID
    public let normalizedURL: NormalizedSourceURL

    public init(installationID: InstallationID, normalizedURL: NormalizedSourceURL) {
        self.installationID = installationID
        self.normalizedURL = normalizedURL
    }
}

public struct InstalledApplicationKey: Hashable, Codable, Sendable {
    public let deviceID: DeviceID
    public let effectiveBundleID: EffectiveBundleID

    public init(deviceID: DeviceID, effectiveBundleID: EffectiveBundleID) {
        self.deviceID = deviceID
        self.effectiveBundleID = effectiveBundleID
    }
}

public struct SourceApplicationKey: Hashable, Codable, Sendable {
    public let sourceID: SourceID
    public let originalBundleID: OriginalBundleID

    public init(sourceID: SourceID, originalBundleID: OriginalBundleID) {
        self.sourceID = sourceID
        self.originalBundleID = originalBundleID
    }
}

public struct SourceReleaseKey: Hashable, Codable, Sendable {
    public let sourceApplication: SourceApplicationKey
    public let trackID: ReleaseTrackID
    public let version: ReleaseVersion
    public let build: ReleaseBuild?
    public let platform: ReleasePlatformID
    public let artifactDescriptorDigest: ArtifactDescriptorDigest

    public init(
        sourceApplication: SourceApplicationKey,
        trackID: ReleaseTrackID,
        version: ReleaseVersion,
        build: ReleaseBuild?,
        platform: ReleasePlatformID,
        artifactDescriptorDigest: ArtifactDescriptorDigest
    ) {
        self.sourceApplication = sourceApplication
        self.trackID = trackID
        self.version = version
        self.build = build
        self.platform = platform
        self.artifactDescriptorDigest = artifactDescriptorDigest
    }
}

public struct PortalApplicationKey: Hashable, Codable, Sendable {
    public let accountTeam: AccountTeamKey
    public let resourceID: AppleResourceID

    public init(accountTeam: AccountTeamKey, resourceID: AppleResourceID) {
        self.accountTeam = accountTeam
        self.resourceID = resourceID
    }
}

public struct TeamScopedBundleKey: Hashable, Codable, Sendable {
    public let accountTeam: AccountTeamKey
    public let effectiveBundleID: EffectiveBundleID

    public init(accountTeam: AccountTeamKey, effectiveBundleID: EffectiveBundleID) {
        self.accountTeam = accountTeam
        self.effectiveBundleID = effectiveBundleID
    }
}

public struct SigningIdentityKey: Hashable, Codable, Sendable {
    public let certificateID: CertificateID
    public let keyID: KeyID
    public let publicKeyFingerprint: PublicKeyFingerprint
    public let accountTeam: AccountTeamKey?

    public init(
        certificateID: CertificateID,
        keyID: KeyID,
        publicKeyFingerprint: PublicKeyFingerprint,
        accountTeam: AccountTeamKey?
    ) {
        self.certificateID = certificateID
        self.keyID = keyID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.accountTeam = accountTeam
    }
}

public struct ConfigSnapshotID: Hashable, Codable, Sendable {
    public let scope: Scope
    public let schemaVersion: UInt32
    public let revision: ConfigurationRevision

    public init(scope: Scope, schemaVersion: UInt32, revision: ConfigurationRevision) {
        self.scope = scope
        self.schemaVersion = schemaVersion
        self.revision = revision
    }
}

public struct WidgetProjectionIdentity: Hashable, Codable, Sendable {
    public let revision: ProjectionRevision
    public let schemaVersion: UInt32

    public init(revision: ProjectionRevision, schemaVersion: UInt32) {
        self.revision = revision
        self.schemaVersion = schemaVersion
    }
}

public enum NotificationSubjectID: Hashable, Codable, Sendable {
    case device(DeviceID)
    case installedApplication(InstalledAppID)
    case source(SourceID)
    case sourceApplication(SourceAppID)
    case catalogNews(sourceID: SourceID, article: SHA256Digest)
    case operation(OperationID)
    case backup(BackupRecordID)
    case signingIdentity(IdentityID)
}

public struct NotificationID: Hashable, Codable, Sendable {
    public let installationID: InstallationID
    public let subjectID: NotificationSubjectID
    public let kind: NotificationKindID
    public let eventGeneration: NotificationGeneration

    public init(
        installationID: InstallationID,
        subjectID: NotificationSubjectID,
        kind: NotificationKindID,
        eventGeneration: NotificationGeneration
    ) {
        self.installationID = installationID
        self.subjectID = subjectID
        self.kind = kind
        self.eventGeneration = eventGeneration
    }
}

public enum KeyOwnerScope: Hashable, Codable, Sendable {
    case installation(InstallationID)
    case account(AccountID)
    case team(AccountTeamKey)
}

public struct PublicKeyReferenceKey: Hashable, Codable, Sendable {
    public let owner: KeyOwnerScope
    public let fingerprint: PublicKeyFingerprint

    public init(owner: KeyOwnerScope, fingerprint: PublicKeyFingerprint) {
        self.owner = owner
        self.fingerprint = fingerprint
    }
}
