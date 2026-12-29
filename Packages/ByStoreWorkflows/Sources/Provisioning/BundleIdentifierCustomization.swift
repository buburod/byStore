import ByStoreDomain
import CryptoKit
import Foundation

/// M07 freezes one executable graph before any Portal mutation. M08 uses the corresponding
/// per-target rewrites when applying the signing plan to the same stage.
public enum BundleIdentifierCustomization {
    public enum Choice: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case saved
        case confirmed(identifier: EffectiveBundleID?, appendTeamID: Bool)

        public var description: String { "BundleIdentifierCustomization.Choice(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The M08 reader supplies fields from the exact digest-bound Info.plist. Other declarations
    /// and nested code are untouched by this M07 plan.
    public struct Metadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let target: BundleTarget
        public let infoPlistDigest: ByStoreDomain.SHA256Digest
        public let schedulerIdentifiers: [String]
        public let exportedTypeIdentifiers: [String]

        public init(target: BundleTarget, infoPlistDigest: ByStoreDomain.SHA256Digest,
                    schedulerIdentifiers: [String] = [], exportedTypeIdentifiers: [String] = []) {
            self.target = target
            self.infoPlistDigest = infoPlistDigest
            self.schedulerIdentifiers = schedulerIdentifiers
            self.exportedTypeIdentifiers = exportedTypeIdentifiers
        }

        public var description: String { "BundleIdentifierCustomization.Metadata(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The owning composition supplies current M07 revisions, the exact M11 slot and the
    /// current M05 listing. These observations grant no Portal mutation.
    public struct Inventory: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: FrozenContext
        public let applicationScope: SettingScope
        public let applicationRevision: ConfigurationRevision
        public let portalScope: AccountTeamScope
        public let appIDPages: [PortalSnapshot]
        public let groups: [PortalAppGroupDescriptor]
        public let device: DeviceID
        public let occupied: Set<InstalledApplicationKey>
        public let installed: InstalledApplicationRecord?

        public init(context: FrozenContext, applicationScope: SettingScope, applicationRevision: ConfigurationRevision,
                    portalScope: AccountTeamScope, appIDPages: [PortalSnapshot], groups: [PortalAppGroupDescriptor] = [],
                    device: DeviceID, occupied: Set<InstalledApplicationKey> = [], installed: InstalledApplicationRecord? = nil) {
            self.context = context
            self.applicationScope = applicationScope
            self.applicationRevision = applicationRevision
            self.portalScope = portalScope
            self.appIDPages = appIDPages
            self.groups = groups
            self.device = device
            self.occupied = occupied
            self.installed = installed
        }

        public var description: String { "BundleIdentifierCustomization.Inventory(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Rewrite: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let target: BundleTarget
        public let sourceInfoPlistDigest: ByStoreDomain.SHA256Digest
        public let schedulerIdentifiers: [String]
        public let discoveryTypeIdentifier: String
        public let reusablePortalID: PortalResourceKey?

        public var description: String { "BundleIdentifierCustomization.Rewrite(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Plan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let stage: StageLease
        public let applicationScope: SettingScope
        public let applicationRevision: ConfigurationRevision
        public let installedRevision: InstalledApplicationRevision?
        public let portalRevision: PortalSnapshotRevision
        public let device: DeviceID
        public let rewrites: [Rewrite]

        public var targets: [BundleTarget] { rewrites.map(\.target) }

        public var description: String { "BundleIdentifierCustomization.Plan(<redacted>)" }
        public var debugDescription: String { description }
    }

    public static func plan(
        stage: StageLease, manifest: BundleManifest, configuration: M07FrozenProvisioningConfiguration,
        inventory: Inventory, metadata: [Metadata], choice: Choice = .saved,
        discoveryNamespace: PortalBundleIdentifier, at now: MonotonicInstant
    ) throws -> Plan {
        let context = configuration.context
        try stage.validate(operation: stage.operation, context: context, at: now)
        let scope = context.scope
        let appScope = configuration.application.scope
        guard stage.manifestID == manifest.id, stage.source.id == manifest.artifactID,
              inventory.context == context, inventory.applicationScope == appScope,
              inventory.applicationRevision == configuration.application.revision,
              inventory.portalScope.scope.installationID == scope.installationID,
              inventory.portalScope.accountID == scope.accountID, inventory.portalScope.teamID == scope.teamID,
              inventory.portalScope.generations.account == context.generations.account,
              inventory.portalScope.generations.session == context.generations.session,
              inventory.portalScope.generations.team == context.generations.team,
              scope.deviceID.map({ $0 == inventory.device }) ?? true,
              appScope.identity.deviceID.map({ $0 == inventory.device }) ?? true,
              let account = scope.accountID, let teamID = scope.teamID,
              context.generations.account != nil, context.generations.session != nil, context.generations.team != nil else {
            throw failure(.staleGeneration, stage)
        }
        let team = AccountTeamKey(accountID: account, appleTeamID: teamID)
        guard metadata.count <= ProvisionRequest.maximumTargets,
              inventory.occupied.count <= InstalledApplicationsQuery.maximumItems,
              inventory.occupied.allSatisfy({ $0.deviceID == inventory.device }),
              inventory.groups.count <= ProvisionRequest.maximumTargets * 128,
              Set(inventory.groups.map(\.key)).count == inventory.groups.count,
              inventory.groups.allSatisfy({ $0.key.accountTeam == team }),
              Set(metadata.map { $0.target.path }).count == metadata.count,
              metadata.allSatisfy({ validIdentifiers($0.schedulerIdentifiers) && validIdentifiers($0.exportedTypeIdentifiers) }),
              !discoveryNamespace.rawValue.contains("_") else { throw failure(.invalidInput, stage) }
        let graph = manifest.targets.filter { $0.kind != .nestedCode }
        guard graph.count == metadata.count, Set(graph.map(\.path)) == Set(metadata.map { $0.target.path }),
              let main = graph.first(where: { $0.kind == .mainApplication }) else { throw failure(.invalidInput, stage) }
        let installed = try retained(inventory, main: manifest.originalMainBundleID, team: team, stage: stage)
        let effective = try selectedIdentifier(manifest.originalMainBundleID, installed: installed, configuration: configuration,
                                               choice: choice, team: teamID, stage: stage)
        guard !inventory.occupied.contains(where: {
            $0.effectiveBundleID.rawValue.lowercased() == effective.rawValue.lowercased() && $0 != installed?.key
        }) else { throw failure(.conflictingIdentity, stage) }
        let (portalRevision, existing) = try portalInventory(inventory, stage: stage)
        if case .portal(let application) = appScope.identity.appID,
           existing[effective.rawValue.lowercased()]?.key.resourceID.rawValue != application.resourceID.rawValue {
            throw failure(.staleGeneration, stage)
        }
        let notes = Dictionary(uniqueKeysWithValues: metadata.map { ($0.target.path, $0) })
        let groups = Dictionary(uniqueKeysWithValues: inventory.groups.map { ($0.key.identity, $0.identifier) })
        let retainedExtensions = installed?.extensions ?? []
        guard Set(retainedExtensions.map(\.originalBundleID)).count == retainedExtensions.count else {
            throw failure(.conflictingIdentity, stage)
        }
        let inherited = Dictionary(uniqueKeysWithValues: retainedExtensions.map { ($0.originalBundleID, $0) })
        var usedIDs: Set<String> = []
        var usedTasks: Set<String> = []
        let declaredTypes = Set(metadata.flatMap(\.exportedTypeIdentifiers).map { $0.lowercased() })
        var rewrites: [Rewrite] = []

        for node in graph {
            guard let note = notes[node.path], note.infoPlistDigest == node.infoPlistDigest,
                  let original = node.originalBundleID, original == note.target.originalBundleID,
                  node.parentPath == note.target.parentPath,
                  (node.kind == .mainApplication) == (note.target.kind == .application),
                  note.target.appGroups.allSatisfy({ $0.accountTeam == team }) else {
                throw failure(.invalidInput, stage)
            }
            let target = note.target
            let effectiveID: EffectiveBundleID
            let priorGroups: [AccountTeamResourceKey]
            if node.kind == .mainApplication {
                effectiveID = effective
                priorGroups = installed?.appGroups ?? []
            } else {
                let prefix = manifest.originalMainBundleID.rawValue + "."
                guard node.parentPath == main.path, original.rawValue.hasPrefix(prefix) else {
                    throw failure(.invalidInput, stage)
                }
                let previous = inherited[original]
                let suffix = original.rawValue.dropFirst(manifest.originalMainBundleID.rawValue.count)
                effectiveID = previous?.effectiveBundleID ?? EffectiveBundleID(effective.rawValue + suffix)
                guard effectiveID.rawValue.hasPrefix(effective.rawValue + ".") else {
                    throw failure(.conflictingIdentity, stage)
                }
                priorGroups = previous?.appGroups ?? []
            }
            let normalized = effectiveID.rawValue.lowercased()
            let identifier = try PortalBundleIdentifier(rawValue: effectiveID.rawValue)
            guard usedIDs.insert(normalized).inserted,
                  existing[normalized].map({ $0.bundleIdentifier == identifier }) ?? true else {
                throw failure(.conflictingIdentity, stage)
            }
            let groupIDs = Set(target.appGroups.map(\.identifier))
            guard priorGroups.allSatisfy({ groups[$0].map(groupIDs.contains) == true }) else {
                throw failure(.conflictingIdentity, stage)
            }
            let tasks = try scheduler(note.schedulerIdentifiers, original: original.rawValue, effective: effectiveID.rawValue, stage: stage)
            guard tasks.allSatisfy({ usedTasks.insert($0.lowercased()).inserted }) else {
                throw failure(.conflictingIdentity, stage)
            }
            let discovery = "\(discoveryNamespace.rawValue).installed.\(try discoveryDigest(normalized))"
            guard (try? PortalBundleIdentifier(rawValue: discovery)) != nil,
                  !declaredTypes.contains(discovery.lowercased()) else { throw failure(.conflictingIdentity, stage) }
            let approved = try BundleTarget(path: target.path, kind: target.kind, parentPath: target.parentPath,
                originalBundleID: original, effectiveBundleID: effectiveID, capabilities: target.capabilities,
                appGroups: target.appGroups, entitlements: target.entitlements)
            rewrites.append(.init(target: approved, sourceInfoPlistDigest: node.infoPlistDigest,
                                  schedulerIdentifiers: tasks, discoveryTypeIdentifier: discovery,
                                  reusablePortalID: existing[normalized]?.key))
        }
        return Plan(stage: stage, applicationScope: appScope, applicationRevision: inventory.applicationRevision,
                    installedRevision: installed?.revision, portalRevision: portalRevision, device: inventory.device,
                    rewrites: rewrites.sorted { $0.target.path.rawValue < $1.target.path.rawValue })
    }

    private static func retained(_ inventory: Inventory, main: OriginalBundleID, team: AccountTeamKey,
                                 stage: StageLease) throws -> InstalledApplicationRecord? {
        switch inventory.applicationScope.identity.appID {
        case .installed(let key):
            guard let installed = inventory.installed, installed.key == key, key.deviceID == inventory.device,
                  installed.scope == inventory.applicationScope.identity,
                  installed.scope.accountID == team.accountID, installed.scope.teamID == team.appleTeamID,
                  installed.originalMainBundleID == main, installed.activity != .tombstone,
                  installed.evidence.level == .independentlyObserved || installed.evidence.level == .cryptographicallyVerified else {
                throw failure(.staleGeneration, stage)
            }
            return installed
        case .catalog(let catalog):
            guard catalog.originalBundleID == main, inventory.installed == nil else { throw failure(.staleGeneration, stage) }
        case .portal(let application):
            guard application.accountTeam == team, inventory.installed == nil else { throw failure(.staleGeneration, stage) }
        case nil:
            throw failure(.invalidInput, stage)
        }
        return nil
    }

    private static func selectedIdentifier(_ original: OriginalBundleID, installed: InstalledApplicationRecord?,
                                           configuration: M07FrozenProvisioningConfiguration, choice: Choice,
                                           team: AppleTeamID, stage: StageLease) throws -> EffectiveBundleID {
        switch choice {
        case .saved:
            if let installed { return installed.key.effectiveBundleID }
            let base = configuration.application.customBundleIdentifier?.rawValue ?? original.rawValue
            return try resolved(base, appending: configuration.session.appendTeamID ? team : nil)
        case .confirmed(let identifier, let append):
            guard configuration.global.requestedCustomBundleIdentifier, configuration.context.interactionPolicy == .foreground else {
                throw failure(.userRejected, stage)
            }
            let result = try resolved(identifier?.rawValue ?? original.rawValue, appending: append ? team : nil)
            guard installed.map({ $0.key.effectiveBundleID == result }) ?? true else {
                throw failure(.conflictingIdentity, stage)
            }
            return result
        }
    }

    private static func resolved(_ base: String, appending team: AppleTeamID?) throws -> EffectiveBundleID {
        try PortalBundleIdentifier(rawValue: base + (team.map { "." + $0.rawValue } ?? "")).value
    }

    private static func portalInventory(_ inventory: Inventory, stage: StageLease) throws
        -> (PortalSnapshotRevision, [String: PortalAppIDDescriptor]) {
        // The established M05 traversal ceiling is 1,024 bounded pages.
        guard (1...1_024).contains(inventory.appIDPages.count),
              let first = inventory.appIDPages.first, first.page.offset == 0 else {
            throw failure(.unavailable, stage)
        }
        var entries: [String: PortalAppIDDescriptor] = [:]
        var expected: PortalPageRequest? = first.page
        var keys: Set<PortalResourceKey> = []
        for page in inventory.appIDPages {
            guard page.kind == .appID, page.scope == inventory.portalScope, page.revision == first.revision,
                  page.page == expected else { throw failure(.staleGeneration, stage) }
            for resource in page.resources {
                guard case .appID(let descriptor) = resource,
                      keys.insert(descriptor.key).inserted else { throw failure(.conflictingIdentity, stage) }
                let name = descriptor.bundleIdentifier.rawValue.lowercased()
                guard entries.updateValue(descriptor, forKey: name) == nil else { throw failure(.conflictingIdentity, stage) }
            }
            expected = page.nextPage
        }
        guard expected == nil else { throw failure(.unavailable, stage) }
        return (first.revision, entries)
    }

    private static func validIdentifiers(_ values: [String]) -> Bool {
        values.count <= 256 && values.allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 1_024 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    private static func scheduler(_ values: [String], original: String, effective: String,
                                  stage: StageLease) throws -> [String] {
        let rewritten = values.map { value -> String in
            if value == original || value.hasPrefix(original + ".") {
                if effective.hasPrefix(original + "."), value == effective || value.hasPrefix(effective + ".") {
                    return value
                }
                return effective + value.dropFirst(original.count)
            }
            return value
        }
        guard validIdentifiers(rewritten) else { throw failure(.invalidInput, stage) }
        var seen: Set<String> = []
        return rewritten.filter { seen.insert($0).inserted }
    }

    private static func discoveryDigest(_ value: String) throws -> String {
        try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Data(value.utf8)))).hex
    }

    private static func failure(_ code: FailureCode, _ stage: StageLease) -> Failure {
        Failure(classification: .init(domain: .authorization, code: code, phase: .validating,
            retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: stage.operation.operationID, attemptID: stage.operation.attemptID, scope: stage.context.scope)
    }
}
