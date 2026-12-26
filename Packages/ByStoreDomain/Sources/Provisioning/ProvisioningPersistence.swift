import Foundation

/// Private metadata for one immutable CMS digest in its original owner scope.
/// A retired record retains its exact file binding until owner-approved disposal.
@_spi(PrivateStore)
public struct ProvisioningProfileRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let profile: ProvisioningProfile
    public let file: ProtectedFileReference
    public let retired: Bool

    public init(profile: ProvisioningProfile, file: ProtectedFileReference, retired: Bool = false) throws {
        guard file.owner == .provisioning, file.revision == 2, file.digest == profile.profileID.digest,
              file.scope.accountID == profile.accountTeam.accountID,
              file.scope.teamID == profile.accountTeam.appleTeamID,
              file.scope.sourceID == nil,
              StoreRevision.generationsFit(file.generations, scope: file.scope),
              profile.signatureTrust == .cryptographicallyVerified,
              profile.trustEvidence?.profileID == profile.profileID else {
            throw PersistenceContractFailure.make(.invalidInput, operation: file.operation, scope: file.scope)
        }
        self.profile = profile
        self.file = file
        self.retired = retired
    }

    public var description: String { "ProvisioningProfileRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// One committed draft authorization. Path and effective ID are recorded together.
/// The stored observation carries no current Apple, signing or device authority.
@_spi(PrivateStore)
public struct ProvisioningAuthorizationRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public struct Target: Hashable, Sendable, CustomDebugStringConvertible {
        public let path: BundleRelativePath
        public let effectiveID: EffectiveBundleID

        public init(path: BundleRelativePath, effectiveID: EffectiveBundleID) {
            self.path = path
            self.effectiveID = effectiveID
        }

        public var debugDescription: String { "ProvisioningAuthorizationRecord.Target(<redacted>)" }
    }

    public let profiles: ProfileSet
    public let targets: [Target]
    public let files: [ProtectedFileReference]

    public init(profiles: ProfileSet, targets: [Target], files: [ProtectedFileReference]) throws {
        let paths = Set(targets.map(\.path))
        let digests = Set(profiles.assignments.map { $0.profile.profileID.digest })
        guard !profiles.assignments.isEmpty, !profiles.requiresReconciliation, profiles.receipt.outcome != .cancelled,
              paths.count == targets.count, paths == Set(profiles.assignments.map(\.targetPath)),
              Set(files.map(\.digest)) == digests, files.count == digests.count,
              Set(files.map(\.id)).count == files.count,
              files.allSatisfy({
                  $0.owner == .provisioning && $0.revision == 2 && $0.scope == profiles.scope.scope
                      && $0.generations == profiles.scope.generations
              }),
              targets.allSatisfy({ profiles.profile(for: $0.path)?.bundlePattern.matches($0.effectiveID) == true }) else {
            throw PersistenceContractFailure.make(.invalidInput, operation: profiles.operation, scope: profiles.scope.scope)
        }
        self.profiles = profiles
        self.targets = targets.sorted { $0.path.rawValue < $1.path.rawValue }
        self.files = files.sorted { $0.digest.bytes.lexicographicallyPrecedes($1.digest.bytes) }
    }

    public var description: String { "ProvisioningAuthorizationRecord(<redacted>)" }
    public var debugDescription: String { description }
}
