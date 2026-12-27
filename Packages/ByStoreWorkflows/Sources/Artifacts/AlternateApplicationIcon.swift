import ByStoreDomain
import CryptoKit
import Foundation

public enum AlternateApplicationIconSelection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case useRetained
    case restoreOriginal
    case replace(ArtifactLease)

    public var description: String { "AlternateApplicationIconSelection(<redacted>)" }
    public var debugDescription: String { description }
}

/// Applies an installed app's own image choice. ByStore's application icon is outside this plan.
public struct AlternateApplicationIcon: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let source: ArtifactRef?
    public let retainedOverride: M08AlternateIconOverride?
    public let needsSelection: Bool
    private let stage: StageLease
    private let manifest: BundleManifest

    public init(
        stage: StageLease, manifest: BundleManifest, context: FrozenContext, configuration: M08FrozenJobConfiguration,
        saved: M08ApplicationConfiguration?, selection: AlternateApplicationIconSelection?, isStoreUpdate: Bool,
        at now: MonotonicInstant
    ) throws {
        try stage.validate(operation: stage.operation, context: context, at: now)
        guard stage.manifestID == manifest.id, stage.source.id == manifest.artifactID,
              configuration.scope.identity.installationID == context.scope.installationID,
              configuration.revision == context.configurationRevision,
              saved.map({ $0.scope.identity == context.scope }) ?? true else {
            throw iconWorkflowFailure(.staleGeneration, stage: stage)
        }
        self.stage = stage
        self.manifest = manifest
        needsSelection = selection == nil && !isStoreUpdate && configuration.configuration.customizeAppIcon
        switch selection {
        case .replace(let selected):
            try selected.validate(operation: stage.operation, scope: context.scope, generations: context.generations, at: now)
            source = selected.artifact
            retainedOverride = nil
        case .restoreOriginal:
            // Each candidate starts from the immutable original. No saved record is deleted.
            source = nil
            retainedOverride = nil
        case .useRetained, nil:
            source = saved?.alternateIcon.protectedPNG
            retainedOverride = source == nil ? nil : saved?.alternateIcon
        }
    }

    public func plan(
        _ rendering: BundleIconRendering?, stage currentStage: StageLease, context: FrozenContext,
        revision: UInt64, at now: MonotonicInstant
    ) throws -> CustomizationPlan {
        try currentStage.validate(operation: stage.operation, context: context, at: now)
        guard currentStage == stage else { throw iconWorkflowFailure(.staleGeneration, stage: stage) }
        guard !needsSelection else { throw iconWorkflowFailure(.unavailable, stage: stage) }
        var changes: [CustomizationChange] = []
        if let source {
            guard let rendering, rendering.stage == stage, rendering.source == source,
                  let main = manifest.targets.first(where: { $0.kind == .mainApplication }) else {
                throw iconWorkflowFailure(.staleGeneration, stage: stage)
            }
            changes.append(.replaceIcon(target: main.path, contentDigest: rendering.digest))
        } else if rendering != nil {
            throw iconWorkflowFailure(.invalidInput, stage: stage)
        }
        let fields = [manifest.id.digest.hex, stage.operation.operationID.rawValue.uuidString,
                      stage.operation.attemptID.rawValue.uuidString, String(revision),
                      source?.id.digest.digest.hex ?? "", rendering?.digest.hex ?? "",
                      rendering.map { String($0.scale) } ?? ""]
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: JSONEncoder().encode(fields))))
        return try CustomizationPlan(operation: stage.operation, manifest: manifest, revision: revision,
            digest: .init(digest: digest), changes: changes)
    }

    public var description: String { "AlternateApplicationIcon(<redacted>)" }
    public var debugDescription: String { description }
}

private func iconWorkflowFailure(_ code: FailureCode, stage: StageLease) -> Failure {
    Failure(classification: .init(domain: .artifact, code: code, phase: .customized,
        retry: code == .unavailable ? .userAction : .never, effectCertainty: .unavailable,
        recoveryAction: code == .unavailable ? .chooseSupportedCapability : .none),
        operationID: stage.operation.operationID, attemptID: stage.operation.attemptID, scope: stage.context.scope)
}
