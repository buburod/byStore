@_spi(BoundedInput) import ByStoreDomain
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Bounded ImageIO rendering and a complete replacement set for the exclusive stage owner.
/// The protected original and the saved image remain separate immutable objects.
public enum BundleIconCustomizer {
    public struct Rendered: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let binding: BundleIconRendering
        public let png: Data
        fileprivate init(binding: BundleIconRendering, png: Data) { self.binding = binding; self.png = png }
        /// The M08 owner stages these exact PNG bytes with the existing M17 file writer.
        public func retentionCandidate(at now: MonotonicInstant) throws -> ArtifactRef {
            let stage = binding.stage
            try stage.validate(operation: stage.operation, context: stage.context, at: now)
            guard case .installed? = stage.context.scope.appID else { throw failure(.staleGeneration, stage: stage) }
            return try ArtifactRef(id: .init(digest: .init(digest: binding.digest), kind: .init("png")),
                                   byteCount: UInt64(png.count), manifestID: stage.manifestID, storageReferenceID: UUID())
        }

        /// A staged write alone does not establish a saved icon. Bind only the M08 owner's
        /// committed readback, then submit metadata through the existing SET-130 owner CAS.
        public func retainedOverride(_ stored: OriginalPayloadLease, at now: MonotonicInstant) throws -> M08AlternateIconOverride {
            let stage = binding.stage
            try stage.validate(operation: stage.operation, context: stage.context, at: now)
            guard case .installed(let target)? = stage.context.scope.appID,
                  stored.lease.artifact.id.kind.rawValue == "png",
                  stored.lease.artifact.manifestID == stage.manifestID else {
                throw failure(.staleGeneration, stage: stage)
            }
            let request = try OriginalPayloadRequest(
                artifactID: .init(digest: .init(digest: binding.digest), kind: .init("png")),
                byteCount: UInt64(png.count), operation: stage.operation, scope: stage.context.scope,
                generations: stage.context.generations, deadline: stage.deadline)
            try stored.validate(for: request, at: now)
            let size = UInt32(binding.scale) * 60
            return try M08AlternateIconOverride(protectedPNG: stored.lease.artifact,
                targetBundleIdentifier: target.effectiveBundleID, pixelWidth: size, pixelHeight: size)
        }

        public var description: String { "BundleIconCustomizer.Rendered(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Replacement: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let plistPath: BundleRelativePath
        public let originalPlistDigest: ByStoreDomain.SHA256Digest
        public let plist: Data
        public let pngPath: BundleRelativePath
        public let png: Data?
        public var description: String { "BundleIconCustomizer.Replacement(<redacted>)" }
        public var debugDescription: String { description }
    }

    public static func render(
        _ bytes: Data, image lease: ArtifactLease, retained: M08AlternateIconOverride?,
        stage: StageLease, context: FrozenContext, scale: UInt8, at now: MonotonicInstant
    ) throws -> Rendered {
        try stage.validate(operation: stage.operation, context: context, at: now)
        try lease.validate(operation: stage.operation, scope: context.scope, generations: context.generations, at: now)
        guard (1...3).contains(scale), !bytes.isEmpty, UInt64(bytes.count) <= M08Settings.maximumAlternateIconBytes,
              UInt64(bytes.count) == lease.artifact.byteCount else { throw failure(.invalidInput, stage: stage) }
        guard try digest(bytes) == lease.artifact.id.digest.digest else { throw failure(.integrityFailure, stage: stage) }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? UInt32,
              let height = properties[kCGImagePropertyPixelHeight] as? UInt32,
              (1...M08Settings.maximumAlternateIconDimension).contains(width),
              (1...M08Settings.maximumAlternateIconDimension).contains(height) else {
            throw failure(.invalidInput, stage: stage)
        }
        let isPNG = CGImageSourceGetType(source) == UTType.png.identifier as CFString
        if let retained {
            guard retained.protectedPNG == lease.artifact, retained.pixelWidth == width, retained.pixelHeight == height,
                  isPNG, case .installed(let installed)? = context.scope.appID,
                  retained.targetBundleIdentifier == installed.effectiveBundleID else {
                throw failure(.integrityFailure, stage: stage)
            }
        }
        let size = Int(scale) * 60
        // Downsample to the smallest image that still covers a square of the requested size.
        let cover = min(Double(max(width, height)), ceil(Double(size) * Double(max(width, height)) / Double(min(width, height))))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(cover),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw failure(.invalidInput, stage: stage)
        }
        let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
        let png: Data
        if isPNG, width == size, height == size, orientation == 1 {
            png = bytes
        } else {
            guard let surface = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw failure(.unavailable, stage: stage)
            }
            let factor = max(Double(size) / Double(bitmap.width), Double(size) / Double(bitmap.height))
            let width = Double(bitmap.width) * factor
            let height = Double(bitmap.height) * factor
            surface.interpolationQuality = .high
            surface.draw(bitmap, in: CGRect(x: (Double(size) - width) / 2, y: (Double(size) - height) / 2, width: width, height: height))
            let buffer = NSMutableData()
            guard let rendered = surface.makeImage(),
                  let sink = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else {
                throw failure(.unavailable, stage: stage)
            }
            CGImageDestinationAddImage(sink, rendered, nil)
            guard CGImageDestinationFinalize(sink), UInt64(buffer.length) <= M08Settings.maximumAlternateIconBytes else {
                throw failure(.invalidInput, stage: stage)
            }
            png = buffer as Data
        }
        if Task.isCancelled { throw failure(.cancelled, stage: stage) }
        return try Rendered(binding: .init(source: lease.artifact, stage: stage, digest: digest(png), scale: scale), png: png)
    }

    public static func replacement(
        _ image: Rendered, plan: CustomizationPlan, stage: StageLease, manifest: BundleManifest,
        context: FrozenContext, originalPlist: Data, at now: MonotonicInstant
    ) throws -> Replacement {
        try stage.validate(operation: plan.operation, context: context, at: now)
        guard stage == image.binding.stage, manifest.id == stage.manifestID, manifest.artifactID == stage.source.id,
              plan.sourceManifestID == manifest.id,
              let main = manifest.targets.first(where: { $0.kind == .mainApplication }),
              plan.changes == [.replaceIcon(target: main.path, contentDigest: image.binding.digest)] else {
            throw failure(.staleGeneration, stage: stage)
        }
        guard UInt64(originalPlist.count) <= ArchivePolicy.maximumStreamingBufferBytes,
              try digest(originalPlist) == main.infoPlistDigest else { throw failure(.integrityFailure, stage: stage) }
        let stem = "CustomAppIcon-" + image.binding.digest.hex.prefix(16)
        let pngPath = try BundleRelativePath(rawValue: main.path.rawValue + "/" + stem + "@\(image.binding.scale)x.png")
        let colliding = main.resources.first {
            $0.path.rawValue.precomposedStringWithCanonicalMapping.lowercased() == pngPath.rawValue.lowercased()
        }
        if let colliding {
            guard colliding.path.rawValue == pngPath.rawValue, colliding.digest == image.binding.digest else {
                throw failure(.conflictingIdentity, stage: stage)
            }
        }
        let plistPath = try BundleRelativePath(rawValue: main.path.rawValue + "/Info.plist")
        do {
            guard var plist = try PropertyListSerialization.propertyList(from: originalPlist, format: nil) as? [String: Any],
                  plist["CFBundleIdentifier"] as? String == manifest.originalMainBundleID.rawValue else {
                throw failure(.invalidInput, stage: stage)
            }
            for key in ["CFBundleIcons", "CFBundleIcons~ipad"] where key == "CFBundleIcons" || plist[key] != nil {
                let icons = plist[key]
                guard icons == nil || icons is [String: Any] else { throw failure(.invalidInput, stage: stage) }
                var entries = icons as? [String: Any] ?? [:]
                entries["CFBundlePrimaryIcon"] = ["CFBundleIconFiles": [stem]]
                plist[key] = entries
            }
            let data = try encodeBundlePropertyList(plist)
            return Replacement(plistPath: plistPath, originalPlistDigest: main.infoPlistDigest, plist: data,
                               pngPath: pngPath, png: colliding == nil ? image.png : nil)
        } catch let failure as Failure { throw failure }
        catch { throw failure(.invalidInput, stage: stage) }
    }

    private static func digest(_ data: Data) throws -> ByStoreDomain.SHA256Digest {
        try .init(bytes: Data(SHA256.hash(data: data)))
    }

    private static func failure(_ code: FailureCode, stage: StageLease) -> Failure {
        Failure(classification: .init(domain: code == .integrityFailure ? .security : code == .cancelled ? .cancellation : .artifact,
            code: code, phase: .customized, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: stage.operation.operationID, attemptID: stage.operation.attemptID, scope: stage.context.scope)
    }
}
