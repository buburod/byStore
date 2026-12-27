import ByStoreDomain

/// The exclusive stage writer consumes only these exact removal roots. The complete
/// graph, including nested code, is checked again on the resulting protected candidate.
public struct ExtensionGraphCustomization: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let removalRoots: [BundleRelativePath]
    public let retainedTargets: [ManifestTarget]
    private let originalStage: StageLease
    private let originalManifest: BundleManifest
    private let plan: CustomizationPlan

    fileprivate init(removalRoots: [BundleRelativePath], retainedTargets: [ManifestTarget], stage: StageLease,
                     manifest: BundleManifest, plan: CustomizationPlan) {
        self.removalRoots = removalRoots
        self.retainedTargets = retainedTargets
        originalStage = stage
        originalManifest = manifest
        self.plan = plan
    }

    public func confirm(candidate: BundleManifest, stage: StageLease, context: FrozenContext,
                        revision: UInt64, at now: MonotonicInstant) throws -> PreparedBundle {
        try stage.validate(operation: plan.operation, context: context, at: now)
        guard stage == originalStage else { throw graphFailure(.staleGeneration, stage: stage) }
        guard candidate.targets == retainedTargets,
              candidate.originalMainBundleID == originalManifest.originalMainBundleID,
              candidate.platform == originalManifest.platform,
              candidate.minimumOSVersion == originalManifest.minimumOSVersion,
              candidate.maximumOSVersion == originalManifest.maximumOSVersion,
              removalRoots.isEmpty ? candidate == originalManifest : candidate.expandedByteCount < originalManifest.expandedByteCount else {
            throw graphFailure(.integrityFailure, stage: stage)
        }
        return try PreparedBundle(plan: plan, stage: stage, outputManifest: candidate, stageRevision: revision)
    }

    public var description: String { "ExtensionGraphCustomization(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ExtensionGraphCustomizer {
    /// The caller supplies digests from its verified exclusive stage, using the existing
    /// confined reader. A missing or changed executable cannot be treated as retained.
    public static func prepare(
        plan: CustomizationPlan, source: BundleManifest, stage: StageLease, context: FrozenContext,
        executables: [BundleRelativePath: SHA256Digest], at now: MonotonicInstant
    ) throws -> ExtensionGraphCustomization {
        try stage.validate(operation: plan.operation, context: context, at: now)
        guard source.artifactID == stage.source.id, source.id == stage.manifestID, source.id == plan.sourceManifestID else {
            throw graphFailure(.staleGeneration, stage: stage)
        }
        let byPath = Dictionary(uniqueKeysWithValues: source.targets.map { ($0.path, $0) })
        let requested = try plan.changes.map { change -> BundleRelativePath in
            guard case .removeExtension(let path) = change, byPath[path]?.kind == .appExtension else {
                throw graphFailure(.invalidInput, stage: stage)
            }
            return path
        }.sorted { $0.rawValue < $1.rawValue }
        let roots = requested.filter { path in
            !requested.contains { parent in path.rawValue.hasPrefix(parent.rawValue + "/") }
        }
        let retained = source.targets.filter { target in
            !roots.contains { root in target.path == root || target.path.rawValue.hasPrefix(root.rawValue + "/") }
        }
        for target in retained {
            if Task.isCancelled { throw graphFailure(.cancelled, stage: stage) }
            guard executables[target.executablePath] == target.executableDigest else {
                throw graphFailure(.integrityFailure, stage: stage)
            }
        }
        return ExtensionGraphCustomization(removalRoots: roots, retainedTargets: retained, stage: stage, manifest: source, plan: plan)
    }
}

private func graphFailure(_ code: FailureCode, stage: StageLease) -> Failure {
    Failure(classification: .init(domain: code == .integrityFailure ? .security : code == .cancelled ? .cancellation : .artifact,
        code: code, phase: .customized, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: .none), operationID: stage.operation.operationID, attemptID: stage.operation.attemptID,
        scope: stage.context.scope)
}
