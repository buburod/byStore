import ByStoreDomain
import CryptoKit
import Foundation

/// A main-profile request still needs independent M07 compatibility and owner admission.
public enum AppExtensionProfileStrategy: Hashable, Sendable {
    case individualProfiles
    case requestCompatibleMainProfile
}

public struct AppExtensionResolution: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let customization: CustomizationPlan
    public let profileStrategy: AppExtensionProfileStrategy
    public let provisioningTargets: [BundleRelativePath]

    fileprivate init(customization: CustomizationPlan, profileStrategy: AppExtensionProfileStrategy,
                     provisioningTargets: [BundleRelativePath]) {
        self.customization = customization
        self.profileStrategy = profileStrategy
        self.provisioningTargets = provisioningTargets
    }

    public var description: String { "AppExtensionResolution(<redacted>)" }
    public var debugDescription: String { description }
}

/// Keeps the choice and the graph bound to the exact exclusive stage. This preparation
/// does not remove a file, select a profile or confirm installation.
public struct AppExtensionPolicy: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let decision: DecisionRequest?
    private let stage: StageLease
    private let manifest: BundleManifest
    private let preference: M08AppExtensionCustomization

    public init(stage: StageLease, manifest: BundleManifest, configuration: M08FrozenJobConfiguration,
                context: FrozenContext, at now: MonotonicInstant) throws {
        try stage.validate(operation: stage.operation, context: context, at: now)
        guard stage.manifestID == manifest.id, stage.source.id == manifest.artifactID,
              configuration.scope.identity.installationID == context.scope.installationID,
              configuration.revision == context.configurationRevision else {
            throw extensionFailure(.staleGeneration, stage: stage)
        }
        let preference = configuration.configuration.customizeAppExtensions
        self.stage = stage
        self.manifest = manifest
        self.preference = preference
        if preference == .promptUser && manifest.targets.contains(where: { $0.kind == .appExtension }) {
            // Presentation labels these choices Keep All, Remove All, Use Main Profile and Cancel.
            decision = try DecisionRequest(id: .init(UUID()), operationID: stage.operation.operationID,
                attemptID: stage.operation.attemptID, generations: context.generations, deadline: stage.deadline,
                choices: [.continueOperation, .reject, .chooseSupportedAlternative, .cancelOperation])
        } else { decision = nil }
    }

    public func resolve(
        stage currentStage: StageLease, context: FrozenContext, answer: DecisionAnswer? = nil,
        consumed: Set<DecisionID> = [], revision: UInt64, at now: MonotonicInstant
    ) throws -> AppExtensionResolution {
        try currentStage.validate(operation: stage.operation, context: context, at: now)
        guard currentStage == stage else { throw extensionFailure(.staleGeneration, stage: stage) }
        let selected: M08AppExtensionCustomization
        if let decision {
            guard context.interactionPolicy == .foreground, let answer else {
                throw extensionFailure(.unavailable, stage: stage)
            }
            let validation = DecisionValidationContext(operationID: stage.operation.operationID,
                attemptID: stage.operation.attemptID, generations: context.generations, consumedRequestIDs: consumed)
            let choice: DecisionChoice
            do { choice = try decision.validate(answer, in: validation, at: now) }
            catch { throw extensionFailure(.staleGeneration, stage: stage) }
            switch choice {
            case .continueOperation: selected = .keepAll
            case .reject: selected = .removeAll
            case .chooseSupportedAlternative: selected = .useMainProfile
            case .cancelOperation: throw extensionFailure(.cancelled, stage: stage)
            default: throw extensionFailure(.invalidInput, stage: stage)
            }
        } else {
            guard answer == nil else { throw extensionFailure(.invalidInput, stage: stage) }
            selected = preference == .promptUser ? .keepAll : preference
        }

        let extensions = manifest.targets.filter { $0.kind == .appExtension }
        let extensionPaths = Set(extensions.map { $0.path.rawValue })
        let removed = selected == .removeAll ? extensions.filter { target in
            var ancestor = target.path.rawValue[...]
            while let separator = ancestor.lastIndex(of: "/") {
                ancestor = ancestor[..<separator]
                if extensionPaths.contains(String(ancestor)) { return false }
            }
            return true
        }.map(\.path) : []
        let pendingProfiles = manifest.targets.compactMap { target -> BundleRelativePath? in
            guard target.kind == .mainApplication || (target.kind == .appExtension && selected != .removeAll) else { return nil }
            return target.path
        }
        let profileStrategy: AppExtensionProfileStrategy = selected == .useMainProfile && !extensions.isEmpty
            ? .requestCompatibleMainProfile : .individualProfiles
        let frozenPlan = [manifest.id.digest.hex, stage.operation.operationID.rawValue.uuidString,
                          stage.operation.attemptID.rawValue.uuidString, String(context.configurationRevision.rawValue),
                          String(revision), selected.rawValue] + removed.map(\.rawValue)
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: JSONEncoder().encode(frozenPlan))))
        let plan = try CustomizationPlan(operation: stage.operation, manifest: manifest, revision: revision,
            digest: .init(digest: digest), changes: removed.map(CustomizationChange.removeExtension))
        return AppExtensionResolution(customization: plan, profileStrategy: profileStrategy, provisioningTargets: pendingProfiles)
    }

    public var description: String { "AppExtensionPolicy(<redacted>)" }
    public var debugDescription: String { description }
}

private func extensionFailure(_ code: FailureCode, stage: StageLease) -> Failure {
    Failure(classification: .init(domain: code == .cancelled ? .cancellation : .artifact, code: code, phase: .customized,
        retry: code == .unavailable ? .userAction : .never,
        effectCertainty: code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: code == .unavailable ? .chooseSupportedCapability : .none),
        operationID: stage.operation.operationID, attemptID: stage.operation.attemptID, scope: stage.context.scope)
}
