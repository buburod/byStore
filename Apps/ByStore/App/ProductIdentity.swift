import ByStoreDomain
import Foundation

/// M01's versioned namespace policy. Issued profiles and observed code signatures remain
/// evidence supplied by the existing provisioning and artifact owners.
struct ProductIdentity: Decodable, Equatable, Sendable {
    enum Role: String, CaseIterable, Sendable {
        case application
        case widget
        case helper
    }

    struct Roles: Decodable, Equatable, Sendable {
        let application: String
        let widget: String
        let helper: String

        subscript(role: Role) -> String {
            switch role {
            case .application: application
            case .widget: widget
            case .helper: helper
            }
        }
    }

    struct Share: Decodable, Equatable, Sendable {
        let widgets: String
        let transfer: String
    }

    struct LaunchURL: Decodable, Equatable, Sendable {
        let name: String
        let scheme: String
    }

    let schemaVersion: Int
    let logical: Roles
    let unsignedFixture: Roles
    let launchURL: LaunchURL
    let groups: Share
    let privateVaultServiceSuffix: String

    private static let maximumManifestBytes = 16_384

    static func bundled(in bundle: Bundle = .main) throws -> Self {
        guard let url = bundle.url(forResource: "ProductIdentity", withExtension: "plist") else {
            throw failure(.unavailable)
        }
        do {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            guard let bytes = try input.read(upToCount: maximumManifestBytes + 1) else {
                throw failure(.invalidInput)
            }
            return try decode(bytes)
        } catch let error as Failure {
            throw error
        } catch {
            throw failure(.persistenceFailure)
        }
    }

    static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= maximumManifestBytes,
              let value = try? PropertyListDecoder().decode(Self.self, from: data),
              value.schemaVersion == 1,
              let base = try? PortalBundleIdentifier(rawValue: value.logical.application),
              base.rawValue == value.logical.application,
              value.logical.widget == value.logical.application + ".widgets",
              value.logical.helper == value.logical.application + ".helper",
              value.launchURL.name == value.logical.application + ".install", value.launchURL.scheme == "bystore",
              value.groups.widgets == "group." + value.logical.application + ".widgets",
              value.groups.transfer == "group." + value.logical.application + ".transfer",
              value.privateVaultServiceSuffix == ".private-vault.v1",
              value.unsignedFixture.application == BuildVariantsAndEntitlements.ProductRole.application.bundleIdentifier,
              value.unsignedFixture.widget == BuildVariantsAndEntitlements.ProductRole.widget.bundleIdentifier,
              value.unsignedFixture.helper == BuildVariantsAndEntitlements.ProductRole.backupHelper.bundleIdentifier else {
            throw failure(.invalidInput)
        }
        return value
    }

    /// The expected executable targets and selected profiles are frozen by the owning signing plan.
    /// Additional group membership is represented only by a specific owner-selected, issued grant.
    struct ApprovedMapping: Sendable, CustomDebugStringConvertible {
        let team: AccountTeamKey
        let targets: [Role: BundleTarget]
        let profilePlan: ProfilePlanDigest
        let profileSetRevision: UInt64
        let applicationIdentifierPrefixes: [Role: String]
        let widgetGroup: ProvisioningGroupAuthorization?
        let transferGroup: ProvisioningGroupAuthorization?
        let replacementTarget: EffectiveBundleID?

        var debugDescription: String { "ProductIdentity.ApprovedMapping(<redacted>)" }
    }

    /// The artifact owner has already verified the code signatures and decoded the exact profiles.
    /// This view carries the namespace claims needed to check the product topology.
    struct SignedTarget: Sendable, CustomDebugStringConvertible {
        let bundleID: EffectiveBundleID
        let team: AppleTeamID
        let applicationIdentifier: String
        let keychainAccessGroups: Set<String>
        let appGroups: Set<PortalGroupIdentifier>
        let profile: ProvisioningProfile

        var debugDescription: String { "ProductIdentity.SignedTarget(<redacted>)" }
    }

    struct MatchedNamespace: Equatable, Sendable, CustomDebugStringConvertible {
        let privateContainer: EffectiveBundleID
        let privateVaultService: String
        let privateVaultAccessGroup: String
        let widgetGroup: PortalGroupIdentifier?
        let transferGroup: PortalGroupIdentifier?

        var debugDescription: String { "ProductIdentity.MatchedNamespace(<redacted>)" }
    }

    func match(
        _ signed: [Role: SignedTarget], mapping: ApprovedMapping,
        profileValidation: ProfileValidation, at now: Date
    ) throws -> MatchedNamespace {
        if Task.isCancelled { throw Self.failure(.cancelled) }
        guard profileValidation.isAuthorized,
              profileValidation.planRevision == mapping.profilePlan,
              profileValidation.profileSetRevision == mapping.profileSetRevision,
              now.timeIntervalSince1970.isFinite, profileValidation.evaluatedAt <= now else {
            throw Self.failure(.staleGeneration)
        }
        guard let app = signed[.application], let widget = signed[.widget],
              Set(signed.keys) == Set(mapping.targets.keys),
              Set(signed.keys) == Set(mapping.applicationIdentifierPrefixes.keys),
              profileValidation.targets.count == signed.count,
              Set(mapping.targets.values.map(\.path)).count == signed.count,
              Set(signed.values.map { $0.bundleID.rawValue.lowercased() }).count == signed.count,
              widget.bundleID.rawValue.hasPrefix(app.bundleID.rawValue + "."),
              signed[.helper]?.bundleID == mapping.replacementTarget,
              mapping.widgetGroup?.identifier != mapping.transferGroup?.identifier
                || mapping.widgetGroup == nil,
              mapping.widgetGroup?.identifier.rawValue.caseInsensitiveCompare(groups.transfer) != .orderedSame,
              mapping.transferGroup?.identifier.rawValue.caseInsensitiveCompare(groups.widgets) != .orderedSame,
              mapping.widgetGroup?.accountTeam == nil || mapping.widgetGroup?.accountTeam == mapping.team,
              mapping.transferGroup?.accountTeam == nil || mapping.transferGroup?.accountTeam == mapping.team else {
            throw Self.failure(.integrityFailure)
        }
        let widgetGroup = mapping.widgetGroup?.identifier
        let transferGroup = mapping.transferGroup?.identifier
        for (role, observation) in signed {
            guard let expected = mapping.targets[role],
                  let prefix = mapping.applicationIdentifierPrefixes[role], !prefix.isEmpty,
                  let binding = profileValidation.targets.first(where: { $0.targetPath == expected.path }),
                  binding.profileID == observation.profile.profileID, binding.isAuthorized,
                  observation.profile.accountTeam == mapping.team,
                  observation.team == mapping.team.appleTeamID,
                  observation.profile.createdAt <= now, now < observation.profile.expiresAt,
                  observation.profile.signatureTrust == .cryptographicallyVerified,
                  let verified = observation.profile.trustEvidence,
                  verified.profileID == observation.profile.profileID, verified.verifiedAt <= now else {
                throw Self.failure(.staleGeneration)
            }
            guard expected.originalBundleID.rawValue == logical[role],
                  observation.bundleID == expected.effectiveBundleID,
                  observation.profile.bundlePattern.matches(observation.bundleID),
                  observation.applicationIdentifier == prefix + "." + observation.bundleID.rawValue,
                  observation.keychainAccessGroups.isSubset(of: [observation.applicationIdentifier]),
                  Self.hasExpectedRole(expected, role: role, appPath: mapping.targets[.application]?.path),
                  !Role.allCases.contains(where: {
                      observation.bundleID.rawValue.lowercased() == unsignedFixture[$0].lowercased()
                  }) else {
                throw Self.failure(.integrityFailure)
            }
            let groupRolesMatch: Bool
            switch role {
            case .application:
                groupRolesMatch = observation.appGroups.isSubset(of: [widgetGroup, transferGroup].compactMap { $0 })
            case .widget:
                groupRolesMatch = observation.appGroups.isSubset(of: [widgetGroup].compactMap { $0 })
            case .helper:
                // Replacement can retain target groups specifically authorized by its own profile.
                // Manager groups require this operation's specific role and approval.
                groupRolesMatch = observation.appGroups.allSatisfy {
                    $0 != widgetGroup && $0.rawValue.caseInsensitiveCompare(groups.widgets) != .orderedSame
                        && ($0.rawValue.caseInsensitiveCompare(groups.transfer) != .orderedSame || $0 == transferGroup)
                }
            }
            guard groupRolesMatch,
                  observation.appGroups == Set(expected.appGroups.map(\.identifier)),
                  expected.appGroups.allSatisfy({ $0.accountTeam == mapping.team }),
                  Set(observation.profile.appGroups).isSuperset(of: expected.appGroups) else {
                throw Self.failure(.userRejected)
            }
        }
        let widgets = widgetGroup.flatMap { group in
            app.appGroups.contains(group) && widget.appGroups.contains(group) ? group : nil
        }
        let transfer = transferGroup.flatMap { group in
            app.appGroups.contains(group) && (signed[.helper]?.appGroups.contains(group) ?? false) ? group : nil
        }
        return MatchedNamespace(privateContainer: app.bundleID,
            privateVaultService: app.bundleID.rawValue + privateVaultServiceSuffix,
            privateVaultAccessGroup: app.applicationIdentifier, widgetGroup: widgets, transferGroup: transfer)
    }

    private static func hasExpectedRole(_ target: BundleTarget, role: Role, appPath: BundleRelativePath?) -> Bool {
        switch role {
        case .application, .helper: target.kind == .application && target.parentPath == nil
        case .widget: target.kind == .appExtension && target.parentPath == appPath
        }
    }

    private static func failure(_ code: FailureCode) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled ? .cancellation : .security, code: code, phase: .validating,
            retry: .never, effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none))
    }
}
