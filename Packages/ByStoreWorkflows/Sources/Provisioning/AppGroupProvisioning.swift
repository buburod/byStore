import ByStoreDomain
import Foundation

/// M07 selects exact group identifiers. M05 admits the create and relationship effects.
public struct AppGroupProvisioning: Sendable {
    private static let entitlementKey = "com.apple.security.application-groups"

    public enum CasingChoice: Sendable { case correct, keepOriginal }

    public struct CasingDecision: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let declared: PortalGroupIdentifier
        public let corrected: PortalGroupIdentifier
        public let originalWithTeamSuffix: PortalGroupIdentifier

        public var description: String { "AppGroupProvisioning.CasingDecision(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum TargetSelection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case frozen(BundleTarget)
        case decisionRequired([CasingDecision])

        public var description: String { "AppGroupProvisioning.TargetSelection(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The M07 owner applies the frozen setting and exact per-group selections before submitting
    /// the target graph. M05 must still authorize the resulting Portal resource operations.
    public static func freezeTarget(
        _ target: BundleTarget, configuration: M07FrozenProvisioningConfiguration,
        membership: TeamMembershipSnapshot, expectedMembership: TeamMembershipReference,
        mainTarget: BundleTarget? = nil, choices: [PortalGroupIdentifier: CasingChoice] = [:]
    ) throws -> TargetSelection {
        let context = configuration.context
        let team = expectedMembership.accountTeam
        guard context.scope.accountID == team.accountID, context.scope.teamID == team.appleTeamID,
              membership.reference == expectedMembership else {
            throw failure(.staleGeneration, operation: context.operationID, scope: context.scope)
        }
        let declared = try groupIdentifiers(target, scope: context.scope)
        guard choices.count <= 128 else { throw failure(.invalidInput, operation: context.operationID, scope: context.scope) }
        // An already resolved target carries exact team-bound identifiers and corresponding
        // entitlement values. In particular, re-freezing it does not append another suffix.
        if declared.isEmpty || !target.appGroups.isEmpty {
            guard choices.isEmpty, declared == Set(target.appGroups.map(\.identifier)),
                  target.appGroups.allSatisfy({ $0.accountTeam == team }) else {
                throw failure(.invalidInput, operation: context.operationID, scope: context.scope)
            }
            return .frozen(target)
        }

        let automatic: Bool
        switch try configuration.global.appGroupIDFixPolicy(membership: membership, expectedMembership: expectedMembership) {
        case .requiredByFreeTeamPolicy: automatic = true
        case .requested(let enabled): automatic = enabled
        case .requiresCurrentTeamClassification:
            throw failure(.unavailable, operation: context.operationID, scope: context.scope)
        }
        let corrected = try PortalGroupIdentifier(rawValue: "group." + target.effectiveBundleID.rawValue)
        var bundleIDs = [target.originalBundleID.rawValue, target.effectiveBundleID.rawValue]
        if target.kind == .appExtension {
            guard let mainTarget, mainTarget.kind == .application, target.parentPath == mainTarget.path,
                  target.originalBundleID.rawValue.hasPrefix(mainTarget.originalBundleID.rawValue + "."),
                  target.effectiveBundleID.rawValue.hasPrefix(mainTarget.effectiveBundleID.rawValue + ".") else {
                throw failure(.invalidInput, operation: context.operationID, scope: context.scope)
            }
            bundleIDs.append(contentsOf: [mainTarget.originalBundleID.rawValue, mainTarget.effectiveBundleID.rawValue])
        }
        var pending: [CasingDecision] = []
        var usedChoices = Set<PortalGroupIdentifier>()
        var selected = Set<PortalGroupIdentifier>()
        for identifier in declared.sorted(by: { $0.rawValue < $1.rawValue }) {
            let raw = String(identifier.rawValue.dropFirst("group.".count))
            let suffixed = try PortalGroupIdentifier(rawValue: identifier.rawValue + "." + team.appleTeamID.rawValue)
            let mismatch = !bundleIDs.contains(raw) && bundleIDs.contains { $0.lowercased() == raw.lowercased() }
            if !mismatch {
                selected.insert(suffixed)
            } else if automatic {
                selected.insert(corrected)
            } else if let choice = choices[identifier] {
                usedChoices.insert(identifier)
                selected.insert(choice == .correct ? corrected : suffixed)
            } else {
                pending.append(.init(declared: identifier, corrected: corrected, originalWithTeamSuffix: suffixed))
            }
        }
        guard usedChoices == Set(choices.keys) else {
            throw failure(.invalidInput, operation: context.operationID, scope: context.scope)
        }
        if !pending.isEmpty { return .decisionRequired(pending) }
        guard Set(selected.map { $0.rawValue.lowercased() }).count == selected.count else {
            throw failure(.conflictingIdentity, operation: context.operationID, scope: context.scope)
        }
        let groups = try selected.map { try ProvisioningGroupAuthorization(accountTeam: team, identifier: $0) }
        var entries = target.entitlements.entries.filter { $0.key != entitlementKey }
        entries.append(try .init(key: entitlementKey, value: .strings(selected.map(\.rawValue).sorted())))
        return .frozen(try BundleTarget(path: target.path, kind: target.kind, parentPath: target.parentPath,
            originalBundleID: target.originalBundleID, effectiveBundleID: target.effectiveBundleID,
            capabilities: target.capabilities, appGroups: groups, entitlements: .init(entries: entries)))
    }

    public struct Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let provisioning: ProvisionPlan
        public let operation: OperationPlan
        public let target: BundleRelativePath

        public init(provisioning: ProvisionPlan, operation: OperationPlan, target: BundleRelativePath) {
            self.provisioning = provisioning
            self.operation = operation
            self.target = target
        }

        public var description: String { "AppGroupProvisioning.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The M05 read owner supplies complete group inventory and current app associations.
    /// A Portal list that omits membership cannot be substituted for an empty membership set.
    public struct Inventory: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let scope: AccountTeamScope
        public let application: PortalAppIDDescriptor
        public let groups: [PortalAppGroupDescriptor]
        public let membership: Set<PortalResourceKey>?

        public init(scope: AccountTeamScope, application: PortalAppIDDescriptor,
                    groups: [PortalAppGroupDescriptor], membership: Set<PortalResourceKey>?) {
            self.scope = scope
            self.application = application
            self.groups = groups
            self.membership = membership
        }

        public var description: String { "AppGroupProvisioning.Inventory(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Change: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let mutation: PortalMutation
        public let policy: PortalObservedPolicy
        fileprivate let request: Request
        fileprivate let reference: SessionReference
        fileprivate let app: PortalAppIDDescriptor
        fileprivate let group: PortalGroupIdentifier
        fileprivate let members: Set<PortalResourceKey>

        public var description: String { "AppGroupProvisioning.Change(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Preparation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case unnecessary
        case alreadyAssigned(PortalAppGroupDescriptor)
        case changeNeeded(Change)

        public var description: String { "AppGroupProvisioning.Preparation(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case created(PortalAppGroupDescriptor, PortalReceipt)
        case assigned(PortalAppGroupDescriptor, PortalReceipt)
        case recoveryRequired(PortalReceipt, Failure?)

        public var description: String { "AppGroupProvisioning.Result(<redacted>)" }
        public var debugDescription: String { description }
    }

    private let portal: any PortalPort
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let readInventory: @Sendable (PortalResourceKey, SessionLease, MonotonicDeadline) async throws -> Inventory
    private let requireCurrent: @Sendable (OperationPlan, BundleAuthorizationPlan, SessionLease) async throws -> Void

    public init(portal: any PortalPort, clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
                readInventory: @escaping @Sendable (PortalResourceKey, SessionLease, MonotonicDeadline) async throws -> Inventory,
                requireCurrent: @escaping @Sendable (OperationPlan, BundleAuthorizationPlan, SessionLease) async throws -> Void) {
        self.portal = portal
        self.clock = clock
        self.wallTime = wallTime
        self.readInventory = readInventory
        self.requireCurrent = requireCurrent
    }

    /// Plans one exact effect. Creation and assignment are independently authorized and observed.
    public func prepare(_ request: Request, group: PortalGroupIdentifier?, session: SessionLease,
                        readSession: SessionLease? = nil, appID: PortalResourceKey? = nil) async throws -> Preparation {
        let plan = request.provisioning.authorization
        let ctx = request.operation.context
        guard ctx.scope == plan.scope.scope, ctx.generations == plan.scope.generations,
              ctx.planDigests.profile == plan.planRevision, ctx.operationID == plan.operation.operationID,
              request.operation.parentOperationID == plan.operation.parentOperationID,
              plan.operation.requestID.map({ $0 == request.operation.requestID }) ?? true,
              plan.deadline.instant <= request.operation.deadline.instant,
              let source = request.provisioning.profileSources.first(where: { $0.targetPath == request.target }),
              let target = plan.targets.first(where: { $0.path == request.target }),
              let teamID = plan.scope.teamID else { throw failure(.staleGeneration, request) }
        try await validate(request, session: session, purpose: .provisioning)
        guard try Self.groupIdentifiers(target, scope: ctx.scope) == Set(target.appGroups.map(\.identifier)) else {
            throw failure(.invalidInput, request)
        }
        if source.source != .acquireNew || target.appGroups.isEmpty { return .unnecessary }
        let team = AccountTeamKey(accountID: plan.scope.accountID, appleTeamID: teamID)
        guard let group, target.appGroups.contains(where: { $0.identifier == group && $0.accountTeam == team }),
              let appID, appID.kind == .appID, appID.accountTeam == team,
              let readSession, readSession.reference == session.reference else {
            throw failure(.invalidInput, request)
        }
        let bundle = try PortalBundleIdentifier(rawValue: target.effectiveBundleID.rawValue)
        let (app, existing, members) = try await observe(appID, bundle: bundle, group: group, request: request, session: readSession)
        let mutation: PortalMutation
        let policy: PortalObservedPolicy
        if let existing {
            if members.contains(existing.key) { return .alreadyAssigned(existing) }
            guard members.count < 128 else { throw failure(.unavailable, request) }
            mutation = .associateAppGroup(appID: appID, appGroup: existing.key)
            policy = .relationship
        } else {
            let key = try PortalResourceKey(accountTeam: team, kind: .appGroup, resourceID: group.rawValue)
            let label = "byStore " + group.rawValue.replacingOccurrences(of: ".", with: " ")
            let name = try PortalDisplayName(rawValue: String(label.prefix(50)).trimmingCharacters(in: .whitespaces))
            mutation = .createAppGroup(key: key, identifier: group, name: name)
            policy = .create
        }
        return .changeNeeded(.init(mutation: mutation, policy: policy, request: request, reference: session.reference,
            app: app, group: group, members: members))
    }

    /// Acknowledgement alone does not establish assignment; reconcile the same effect after
    /// uncertain readback. Never turn a create receipt into authority for an assignment.
    public func apply(_ change: Change, command: PortalCommand, effect: EffectIntent,
                      session: SessionLease, readSession: SessionLease) async throws -> Result {
        let request = change.request
        let plan = request.provisioning.authorization
        guard command.mutation == change.mutation, command.observedPolicy == change.policy,
              command.scope == plan.scope, command.operation == plan.operation,
              session.reference == change.reference, readSession.reference == change.reference,
              effect.planVersion == request.operation.version,
              effect.deadline.instant <= plan.deadline.instant else { throw failure(.invalidInput, request) }
        try check(request, session: readSession, purpose: .portalRead)
        try await validate(request, session: session, purpose: .portalMutation)
        let receipt = try await portal.mutate(command, session: session, effect: effect)
        guard receipt.operation == command.operation, receipt.effectID == effect.effectID, receipt.scope == command.scope else {
            throw failure(.integrityFailure, request)
        }
        guard receipt.certainty == .confirmed else { return .recoveryRequired(receipt, nil) }
        do {
            let (app, found, members) = try await observe(change.app.key, bundle: change.app.bundleIdentifier,
                group: change.group, request: request, session: readSession)
            guard app.recordID == change.app.recordID, let found,
                  receipt.resourceResults.allSatisfy({ if case .present = $0.state { true } else { false } }) else {
                throw failure(.integrityFailure, request)
            }
            switch command.mutation {
            case .createAppGroup(let key, _, let name):
                guard receipt.resourceResults.count == 1, let result = receipt.resourceResults.first,
                      result.key == key, result.createdResource == found.key, found.displayName == name,
                      members == change.members else { throw failure(.integrityFailure, request) }
                return .created(found, receipt)
            case .associateAppGroup(let appID, let groupKey):
                guard found.key == groupKey, Set(receipt.resourceResults.map(\.key)) == [appID, groupKey],
                      members == change.members.union([groupKey]) else { throw failure(.integrityFailure, request) }
                return .assigned(found, receipt)
            default:
                throw failure(.invariantViolation, request)
            }
        } catch {
            return .recoveryRequired(receipt, error as? Failure
                ?? failure(error is CancellationError ? .cancelled : .unavailable, request))
        }
    }

    private func observe(_ key: PortalResourceKey, bundle: PortalBundleIdentifier, group: PortalGroupIdentifier,
                         request: Request, session: SessionLease) async throws
    -> (PortalAppIDDescriptor, PortalAppGroupDescriptor?, Set<PortalResourceKey>) {
        try await validate(request, session: session, purpose: .portalRead)
        let state = try await readInventory(key, session, request.provisioning.authorization.deadline)
        try await validate(request, session: session, purpose: .portalRead)
        guard state.scope == session.scope, state.application.key == key, state.application.bundleIdentifier == bundle else {
            throw failure(.staleGeneration, request)
        }
        guard state.groups.count <= 4_096, let membership = state.membership, membership.count <= 128 else {
            throw failure(.unavailable, request)
        }
        let keys = Set(state.groups.map(\.key))
        guard keys.count == state.groups.count,
              Set(state.groups.map { $0.identifier.rawValue.lowercased() }).count == state.groups.count,
              state.groups.allSatisfy({ $0.key.accountTeam == key.accountTeam }),
              keys.isSuperset(of: membership) else { throw failure(.conflictingIdentity, request) }
        let candidate = state.groups.first { $0.identifier.rawValue.lowercased() == group.rawValue.lowercased() }
        guard candidate.map({ $0.identifier == group }) ?? true else { throw failure(.conflictingIdentity, request) }
        return (state.application, candidate, membership)
    }

    private func validate(_ request: Request, session: SessionLease, purpose: ApplePurpose) async throws {
        try check(request, session: session, purpose: purpose)
        try await requireCurrent(request.operation, request.provisioning.authorization, session)
        try check(request, session: session, purpose: purpose)
    }

    private func check(_ request: Request, session: SessionLease, purpose: ApplePurpose) throws {
        let plan = request.provisioning.authorization
        let now = clock.now()
        let date = wallTime()
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !plan.deadline.isExpired(at: now), !request.operation.context.isExpired(at: date) else {
            throw failure(.deadlineExceeded, request)
        }
        guard plan.deadline.instant <= session.deadline.instant else { throw failure(.invalidInput, request) }
        try session.validate(scope: plan.scope, purpose: purpose, at: now)
        try plan.identity.validate(context: request.operation.context)
        try plan.identityReport.validate(selection: plan.identity, policy: plan.identity.policy, at: date)
    }

    private static func groupIdentifiers(_ target: BundleTarget, scope: Scope) throws -> Set<PortalGroupIdentifier> {
        guard let value = target.entitlements.value(for: entitlementKey) else { return [] }
        guard case .strings(let list) = value, list.count <= 128 else { throw failure(.invalidInput, scope: scope) }
        return Set(try list.map { try PortalGroupIdentifier(rawValue: $0) })
    }

    private func failure(_ code: FailureCode, _ request: Request) -> Failure {
        Self.failure(code, operation: request.operation.operationID, scope: request.operation.context.scope,
                     attempt: request.provisioning.authorization.operation.attemptID)
    }

    private static func failure(_ code: FailureCode, operation: OperationID? = nil, scope: Scope,
                                attempt: AttemptID? = nil) -> Failure {
        Failure(classification: .init(domain: .authorization, code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation, attemptID: attempt, scope: scope)
    }
}
