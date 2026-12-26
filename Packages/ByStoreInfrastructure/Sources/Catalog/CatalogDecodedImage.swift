import ByStoreDomain
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct CatalogDecodedImage: Sendable {
    // At most a single decoded rendition is retained by the presentation.
    public static let maximumBytes = 8 * 1_024 * 1_024
    public static let maximumSourceSide = 8_192
    public static let maximumSourcePixels = 16_777_216
    public static let maximumPreviewSide = 2_048

    public let pixels: CGImage
    public let width: Int
    public let height: Int

    public init(data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), [.png, .jpeg, .heic, .webP].contains(type),
              Self.hasCompleteFrame(in: data, type: type),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= Self.maximumSourceSide, height <= Self.maximumSourceSide,
              width <= Self.maximumSourcePixels / height else { throw Self.invalidImage }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maximumPreviewSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              pixels.width <= Self.maximumPreviewSide, pixels.height <= Self.maximumPreviewSide,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw Self.invalidImage }
        self.pixels = pixels
        self.width = width
        self.height = height
    }

    private static func hasCompleteFrame(in data: Data, type: UTType) -> Bool {
        // ImageIO may return a thumbnail and .statusComplete for a truncated PNG.
        // Require the standard terminal PNG chunk or JPEG marker before decoding those formats.
        switch type {
        case .png: return data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
        case .jpeg: return data.suffix(2).elementsEqual([255, 217])
        default: return true
        }
    }

    private static let invalidImage = Failure(
        classification: .init(domain: .artifact, code: .invalidInput, phase: .validating,
                              retry: .never, effectCertainty: .unavailable, recoveryAction: .none)
    )
}
