@_spi(BoundedInput) import ByStoreDomain
import CoreFoundation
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
                let data = try encodeBundlePropertyList(currentValues)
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

/// Foundation's binary serialization of a bridged dictionary does not guarantee
/// key order. Use the same typed binary encoder as the customization plan.
func encodeBundlePropertyList(_ values: [String: Any]) throws -> Data {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let budget = BundlePlistEncodingBudget()
    let encoded = try encoder.encode(BundlePlistEncodingValue(value: values, budget: budget, depth: 0))
    guard UInt64(encoded.count) <= ArchivePolicy.maximumStreamingBufferBytes else {
        throw BundlePlistEncodingError.limit
    }
    return encoded
}

private enum BundlePlistEncodingError: Error {
    case unsupportedValue
    case limit
}

private final class BundlePlistEncodingBudget {
    private var remainingNodes = ArchivePolicy.maximumEntries
    private var remainingBytes = ArchivePolicy.maximumStreamingBufferBytes

    func countNode(depth: Int) throws {
        guard remainingNodes > 0, depth <= M08Settings.maximumPropertyListNestingDepth else {
            throw BundlePlistEncodingError.limit
        }
        remainingNodes -= 1
    }

    func countBytes(_ count: Int) throws {
        guard UInt64(count) <= remainingBytes else { throw BundlePlistEncodingError.limit }
        remainingBytes -= UInt64(count)
    }

    func checkCollectionSize(_ count: Int) throws {
        guard UInt64(count) <= remainingNodes else { throw BundlePlistEncodingError.limit }
    }
}

private struct BundlePlistEncodingValue: Encodable {
    let value: Any
    let budget: BundlePlistEncodingBudget
    let depth: Int

    func encode(to encoder: any Encoder) throws {
        try budget.countNode(depth: depth)
        var container = encoder.singleValueContainer()
        switch value {
        case let dictionary as [String: Any]:
            try budget.checkCollectionSize(dictionary.count)
            for key in dictionary.keys { try budget.countBytes(key.utf8.count) }
            try container.encode(dictionary.mapValues(child))
        case let array as [Any]:
            try budget.checkCollectionSize(array.count)
            try container.encode(array.map(child))
        case let string as String:
            try budget.countBytes(string.utf8.count)
            try container.encode(string)
        case let data as Data:
            try budget.countBytes(data.count)
            try container.encode(data)
        case let date as Date:
            guard date.timeIntervalSinceReferenceDate.isFinite else { throw BundlePlistEncodingError.unsupportedValue }
            try container.encode(date)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                try container.encode(number.boolValue)
            } else if ["f", "d"].contains(String(cString: number.objCType)) {
                let real = number.doubleValue
                guard real.isFinite else { throw BundlePlistEncodingError.unsupportedValue }
                try container.encode(real)
            } else if number.compare(NSNumber(value: Int64.max)) == .orderedDescending {
                try container.encode(number.uint64Value)
            } else {
                try container.encode(number.int64Value)
            }
        default:
            throw BundlePlistEncodingError.unsupportedValue
        }
    }

    private func child(_ value: Any) -> Self {
        Self(value: value, budget: budget, depth: depth + 1)
    }
}
