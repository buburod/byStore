import ByStoreDomain
import Foundation

/// M07 freezes the per-bundle requests before provisioning. The resulting P05
/// profiles determine the entitlement values delivered to signing.
public enum EntitlementsCustomization {
    public struct Frozen: Hashable, Sendable, CustomDebugStringConvertible {
        public let context: FrozenContext
        public let applicationRevision: ConfigurationRevision
        public let targets: [BundleTarget]

        fileprivate init(configuration: M07FrozenProvisioningConfiguration, targets: [BundleTarget]) {
            context = configuration.context
            applicationRevision = configuration.application.revision
            self.targets = targets
        }

        public var debugDescription: String { "EntitlementsCustomization.Frozen(<redacted>)" }
    }

    public struct TargetGrants: Hashable, Sendable, CustomDebugStringConvertible {
        public let target: BundleTarget
        public let binding: SigningProfileBinding
        public let entitlements: ProvisioningEntitlements

        public var debugDescription: String { "EntitlementsCustomization.TargetGrants(<redacted>)" }
    }

    public struct SigningGrants: Hashable, Sendable, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let context: FrozenContext
        public let applicationRevision: ConfigurationRevision
        public let profilePlan: ProfilePlanDigest
        public let profileRevision: UInt64
        public let targets: [TargetGrants]

        public var debugDescription: String { "EntitlementsCustomization.SigningGrants(<redacted>)" }
    }

    /// Profile-owned identity and debug claims are rederived from the selected profile.
    /// Ignore previous executable values for these keys when preparing a new request.
    private static let profileClaims: Set<String> = [
        "application-identifier", "com.apple.developer.team-identifier", "get-task-allow"
    ]

    public static func freeze(
        _ targets: [BundleTarget], configuration: M07FrozenProvisioningConfiguration,
        membership: TeamMembershipSnapshot, confirmed: [M07EntitlementOverride] = [],
        additionalEntitlements: ProvisioningEntitlements
    ) throws -> Frozen {
        let context = configuration.context
        try check(context, operation: nil)
        guard (1...ProvisionRequest.maximumTargets).contains(targets.count),
              Set(targets.map(\.path)).count == targets.count,
              Set(targets.map(\.effectiveBundleID)).count == targets.count,
              let main = targets.first(where: { $0.kind == .application }),
              targets.allSatisfy({ $0 == main || ($0.kind == .appExtension && $0.parentPath == main.path) }) else {
            throw failure(.invalidInput, context)
        }
        let appScope = configuration.application.scope
        switch appScope.identity.appID {
        case .catalog(let application):
            guard application.originalBundleID == main.originalBundleID else { throw failure(.staleGeneration, context) }
        case .installed(let application):
            guard application.effectiveBundleID == main.effectiveBundleID else { throw failure(.staleGeneration, context) }
        default: break
        }
        let targetIDs = Set(targets.map(\.effectiveBundleID))
        // Check the whole editor response with the owner setting's resource limits.
        // An explicitly empty override in this response is different from an absent entry.
        let validated = try M07ApplicationConfiguration(scope: appScope, revision: configuration.application.revision,
            schemaVersion: configuration.application.schemaVersion, entitlementOverrides: confirmed)
        guard confirmed.allSatisfy({ targetIDs.contains($0.bundleIdentifier) }) else {
            throw failure(.staleGeneration, context)
        }
        let choices = Dictionary(uniqueKeysWithValues:
            (validated.entitlementOverrides ?? []).map { ($0.bundleIdentifier, $0.requestedEntitlements) })
        let frozen = try targets.map { target in
            let source = try ProvisioningEntitlements(entries: target.entitlements.entries.filter { !profileClaims.contains($0.key) })
            let input = try BundleTarget(path: target.path, kind: target.kind, parentPath: target.parentPath,
                originalBundleID: target.originalBundleID, effectiveBundleID: target.effectiveBundleID,
                capabilities: target.capabilities, appGroups: target.appGroups, entitlements: source)
            return try EntitlementCapabilityRegistration.freezeTarget(input, configuration: configuration,
                membership: membership, approvedCustomization: choices[target.effectiveBundleID],
                additionalEntitlements: additionalEntitlements)
        }.sorted { $0.path.rawValue < $1.path.rawValue }
        return Frozen(configuration: configuration, targets: frozen)
    }

    /// Require the owner-published profiles and all their exact protected-file bindings.
    /// This creates an immutable projection for M08; it does not dispatch signing.
    public static func signingGrants(
        for frozen: Frozen, plan: BundleAuthorizationPlan, prepared: MainAndExtensionProfiles.Prepared,
        at now: MonotonicInstant, wallTime: Date
    ) throws -> SigningGrants {
        let grants = try project(frozen, plan: plan, profiles: prepared.profiles, at: now, wallTime: wallTime)
        guard prepared.commit.certainty == .confirmed, prepared.commit.resultingRevision?.value == grants.profileRevision,
              grants.targets.allSatisfy({ target in
                  guard let file = prepared.file(for: target.target.path) else { return false }
                  return file.digest == target.binding.profileID.digest && file.owner == .provisioning
                      && file.scope == plan.scope.scope && file.generations == plan.scope.generations
              }) else {
            throw failure(.integrityFailure, frozen.context, plan.operation)
        }
        return grants
    }

    static func project(
        _ frozen: Frozen, plan: BundleAuthorizationPlan, profiles: ProfileSet,
        at now: MonotonicInstant, wallTime: Date
    ) throws -> SigningGrants {
        let context = frozen.context
        try check(context, operation: plan.operation)
        guard wallTime.timeIntervalSince1970.isFinite, !plan.deadline.isExpired(at: now), !context.isExpired(at: wallTime) else {
            throw failure(.deadlineExceeded, context, plan.operation)
        }
        guard plan.operation.operationID == context.operationID, plan.scope.scope == context.scope,
              plan.scope.generations == context.generations,
              context.planDigests.profile.map({ $0 == plan.planRevision }) ?? true,
              frozen.targets == plan.targets, profiles.operation == plan.operation,
              profiles.scope == plan.scope, profiles.planRevision == plan.planRevision else {
            throw failure(.staleGeneration, context, plan.operation)
        }
        switch profiles.receipt.outcome {
        case .confirmed: break
        case .partial: throw failure(.partialEffect, context, plan.operation)
        case .unknown: throw failure(.unknownOutcome, context, plan.operation)
        case .recoveryRequired:
            let code: FailureCode = profiles.receipt.certainty == .partial ? .partialEffect : .unknownOutcome
            throw failure(code, context, plan.operation)
        case .cancelled: throw failure(.cancelled, context, plan.operation)
        case .noEffect: throw failure(.unavailable, context, plan.operation)
        }
        guard profiles.assignments.map(\.targetPath) == frozen.targets.map(\.path),
              try ProfileValidation.evaluate(profiles, against: plan, at: wallTime).isAuthorized else {
            throw failure(.userRejected, context, plan.operation)
        }
        let grants = try zip(frozen.targets, profiles.assignments).map { target, assignment in
            try check(context, operation: plan.operation)
            let profile = assignment.profile
            let entitlements = try ProvisioningEntitlements(entries: profile.entitlements.entries.filter {
                profileClaims.contains($0.key) || target.entitlements.value(for: $0.key) != nil
            })
            return TargetGrants(target: target, binding: .init(targetPath: target.path, profileID: profile.profileID),
                                entitlements: entitlements)
        }
        // The editor can freeze its choices before the owner assigns a profile plan.
        // Bind that digest only after verifying the exact confirmed plan and target map.
        let boundContext = try FrozenContext(operationID: context.operationID, scope: context.scope,
            configurationRevision: context.configurationRevision, generations: context.generations,
            deadline: context.deadline, interactionPolicy: context.interactionPolicy,
            planDigests: .init(artifact: context.planDigests.artifact, profile: plan.planRevision,
                               identity: context.planDigests.identity),
            backgroundTriggerID: context.backgroundTriggerID)
        return SigningGrants(operation: plan.operation, context: boundContext, applicationRevision: frozen.applicationRevision,
            profilePlan: plan.planRevision, profileRevision: profiles.revision, targets: grants)
    }

    private static func check(_ context: FrozenContext, operation: OperationIdentity?) throws {
        if Task.isCancelled { throw failure(.cancelled, context, operation) }
    }

    private static func failure(_ code: FailureCode, _ context: FrozenContext, _ operation: OperationIdentity? = nil) -> Failure {
        let certainty: EffectCertainty = switch code {
        case .partialEffect: .partial
        case .unknownOutcome: .unknown
        case .cancelled: .cancelled
        default: .unavailable
        }
        let reconcile = certainty == .partial || certainty == .unknown
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .authorization, code: code,
            phase: .profilesPrepared, retry: reconcile ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: reconcile ? .reconcileEffect : .none), operationID: context.operationID,
            attemptID: operation?.attemptID, scope: context.scope)
    }
}
