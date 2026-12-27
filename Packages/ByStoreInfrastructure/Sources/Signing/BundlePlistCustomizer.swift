@_spi(BoundedInput) import ByStoreDomain
import CryptoKit
import Foundation

/// Bounded transformation of the actual plist bytes read by the exclusive stage owner.
/// Nothing is handed to the writer until every requested replacement has been validated.
public enum BundlePlistCustomizer {
    public struct Replacement: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let path: BundleRelativePath
        public let originalDigest: ByStoreDomain.SHA256Digest
        public let data: Data
        public let newDigest: ByStoreDomain.SHA256Digest

        public var description: String { "BundlePlistCustomizer.Replacement(<redacted>)" }
        public var debugDescription: String { description }
    }

    public static func replacements(
        plan: CustomizationPlan, stage: StageLease, manifest: BundleManifest,
        current: FrozenContext, plists: [BundleRelativePath: Data], at now: MonotonicInstant
    ) throws -> [Replacement] {
        try stage.validate(operation: plan.operation, context: current, at: now)
        guard stage.manifestID == manifest.id, stage.source.id == manifest.artifactID,
              plan.sourceManifestID == manifest.id else { throw failure(.staleGeneration, stage: stage) }
        let targets = Dictionary(uniqueKeysWithValues: manifest.targets.map { ($0.path, $0) })
        var output: [Replacement] = []
        for change in plan.changes {
            if Task.isCancelled { throw failure(.cancelled, stage: stage) }
            guard case .applyPropertyList(let path, let override) = change else { continue }
            let plist = try BundleRelativePath(rawValue: path.rawValue + "/Info.plist")
            guard let target = targets[path], target.originalBundleID == override.bundleIdentifier,
                  let original = plists[plist] else { throw failure(.invalidInput, stage: stage) }
            guard UInt64(original.count) <= ArchivePolicy.maximumStreamingBufferBytes else {
                throw failure(.invalidInput, stage: stage)
            }
            guard try digest(original) == target.infoPlistDigest else { throw failure(.integrityFailure, stage: stage) }
            do {
                guard var currentValues = try PropertyListSerialization.propertyList(from: original, format: nil) as? [String: Any],
                      currentValues["CFBundleIdentifier"] as? String == override.bundleIdentifier.rawValue,
                      let changes = try PropertyListSerialization.propertyList(from: override.serializedCustomizationValues(),
                          format: nil) as? [String: Any] else { throw failure(.invalidInput, stage: stage) }
                currentValues.merge(changes) { _, edited in edited }
                let data = try PropertyListSerialization.data(fromPropertyList: currentValues, format: .binary, options: 0)
                guard UInt64(data.count) <= ArchivePolicy.maximumStreamingBufferBytes else {
                    throw failure(.invalidInput, stage: stage)
                }
                output.append(.init(path: plist, originalDigest: target.infoPlistDigest, data: data, newDigest: try digest(data)))
            } catch let failure as Failure { throw failure }
            catch { throw failure(.invalidInput, stage: stage) }
        }
        return output.sorted { $0.path.rawValue.utf8.lexicographicallyPrecedes($1.path.rawValue.utf8) }
    }

    private static func digest(_ data: Data) throws -> ByStoreDomain.SHA256Digest {
        try .init(bytes: Data(SHA256.hash(data: data)))
    }

    private static func failure(_ code: FailureCode, stage: StageLease) -> Failure {
        Failure(classification: .init(domain: code == .integrityFailure ? .security : code == .cancelled ? .cancellation : .artifact,
            code: code, phase: .customized, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: stage.operation.operationID, attemptID: stage.operation.attemptID,
            scope: stage.context.scope)
    }
}
